# 103 — Agent Teams and Missions: Delivery Plan

> Living document. It lists each release and each PR slice of [000-plan.md](000-plan.md). Update
> the **Status** column when a slice starts and when its PR merges. Each slice that ships
> writes its own numbered amendment (`003-…` and up) in this folder.

## Rules for all slices

- One slice is one pull request. Dependent slices use `gh stack`.
- The **Depends on** column is the authority for the order. Its Verify lines can run when only
  those slices (and their dependencies) exist.
- A slice ID has a letter for its kind of work (T tests, A primitives, B Missions, C teams,
  D memory and reach) and does not change after this plan merges. A slice that
  must be split gets letters (A4a, A4b). A new slice gets the next free number of its letter.
- A Verify line that needs a slice that is not in **Depends on** is an error of this plan.
  The slice that merges last owns a check that needs two slices which do not depend on each
  other, or the check goes to the checkpoint or the gate after both.
- **A release is the unit that the person sees and accepts.** A slice can merge when its tests
  pass. The commands and the UI of Missions stay behind one experiment switch (off by default)
  until the acceptance of release 2. Thus a merge order that is not safe for users (for example
  Missions before their restart handling) never reaches a user. Until the person approves the switch at K4, it
  exists only in Debug builds and in the acceptance runner: no Mission starts on a real folder
  of a user before the worktree guard. Each later release has a switch of its own until its
  acceptance: a slice of release 3 that merges while release 2 is accepted already (B14, C1,
  D1 to D3 can) stays behind the switch of release 3.
- **Agents accept a slice; the person accepts a checkpoint and a release.** The agents that
  build a slice check it themselves: the tests, the review loop, and a real run of what the
  slice ships in an isolated instance. They do not ask the person for each pull request. At a
  checkpoint and at a release gate, the agents first do the complete acceptance with real
  agents, from the first command to the last, and keep the evidence. Only then do they tell
  the person, and the person does the short list that a person can see.
- **Contracts are experimental until their release is accepted.** A new command family follows
  the governance of `docs-ai/013-prowl-cli/contracts/` and
  [060](../060-prowl-cli-targeting-and-contract-governance/000-plan.md) (contract, JSON schema,
  error codes, unit tests, one socket integration test), but its contract is marked
  experimental and can change until the release that ships it is accepted. No slice ships a
  temporary command form that a later slice removes.
- When a slice adds a state, an event, or an item kind, it also adds it to each surface that
  exists then. A surface slice shows only what exists when it ships.
- When a file or a command names a feature that a later slice adds, the start is refused with
  an error that names the feature. Prowl never ignores it.
- Each slice updates `docs/` for the behavior that it ships, and the bundled skills when an
  agent must know the command.
- Sizes are relative: S, M, L. A slice larger than L must be split before it starts. The one
  measurement is the spike: two L slices were 7,378 changed lines, of which 28% were product
  code, 58% tests, and 14% documents and schemas.

## Verification: how a slice and a release are accepted

The person does not read each line of this work. Automated tests accept a slice, and a short
run by the person accepts a release. Thus the test scaffold is the first work of release 1, and
it must not need a real model for the tests that run on each pull request.

The scaffold is infrastructure of the project, not of this entry. The stub agent, the
acceptance runner, and the record and replay method have no knowledge of Missions: they work for
each feature that needs an agent in a pane (workflows, agent detection, Remote Mirror, the
commands of the CLI). Their manual is a living document in this folder until a later entry
gives them a home of their own.

### Four layers

| Layer | What runs | Where | Needs |
| --- | --- | --- | --- |
| 1. Machine | The obligation table and the Mission lifecycle are value types: an event goes in, effects come out. Tests give events and check effects and invariants. The model is `WorkflowRunMachine` (`App/Sources/Domain/Workflow/WorkflowRunMachine.swift`). | Each pull request, `make test` | Nothing |
| 2. Harness | A harness interprets the effects against a real store in a temporary folder, with fake launch and delivery boundaries and a test clock. It plays **scenario files**. The model is `WorkflowRunHarness` (`App/Tests/WorkflowRunHarnessTests.swift`). | Each pull request, `make test` | Nothing |
| 3. Stub agents | A real app instance with its own data folder and socket. Scripted **stub agents** run in real panes and play the same scenario files. This layer covers what the harness cannot: the delivery into a terminal, drafts and prompts, the caller identity from the process tree, and a real quit and restart. | Pull requests that change coordination code, and each release | A macOS runner with a window session; no model |
| 4. Live | The scenario of the release with real agents (Claude Code and Codex). The run is **recorded**, and the recording becomes or updates a scenario file. | One time for each release, and when a runtime changes its behavior | Real models; started by hand |

### Scenario files: record one time, replay always

- **The source is the event log of the product.** Each transition of the coordination store
  writes one event row (slice A3). A recording is the export of these rows for one run, with the
  commands that each agent sent and the answers that it got.
- **A scenario file** is a reduced, cleaned recording (the method of
  `scripts/make-detection-fixture.py` for screens): IDs become ordinal names, times and paths
  go away, and each body becomes a short fixed text. It has two parts:
  - *for each agent, a script*: pairs of a trigger and actions. A trigger is an item that
    arrives ("a task", "the notice of submission 1 of task 2", "a question") or a state ("the
    turn starts"). The actions are the commands that the real agent then ran, and the states
    that it showed (working, a prompt, a draft, background work, the end of the turn, an exit).
  - *expectations*: the final state, the invariants of layer 1, and the order of the protocol
    events. Times are not compared; a script reacts to triggers, not to a clock.
- **A replay** gives each script to a fake boundary (layer 2) or to a stub agent (layer 3).
  The same file runs in both layers.
- **Variants come from one recording.** A test changes one thing in a recorded scenario: a quit
  at each point between two events, a repeated command, an old button, a pane that closes, a
  limit that is reached. Thus one live run gives many deterministic tests of failure paths, and
  no failure path needs a model.
- **Drift is visible.** A new live recording is compared with the scenario file that came from
  the last one. A difference in the commands that a real agent sends is a finding about the
  guidance text (the charter card, the guide), not a failed build.

### What exists and what is new

| Need | Today | New |
| --- | --- | --- |
| An app instance that does not touch user data | `PROWL_DEBUG_DATA_DIRECTORY` and `PROWL_CLI_SOCKET`; the launch recipe `ProwlInstance` in `scripts/measure-interaction-counts.py` | The acceptance runner uses the same variables in its own launch recipe, which also isolates the bundle ID and the preferences (T1) |
| An agent that needs no model | None | The stub agent (T1) |
| The stub is an agent for the app | A process is an agent by the name of its program; a runtime with program status reports gets its state from OSC 7501; a draft is read from the screen for three runtimes | A stub runtime in Debug builds with these three inputs, started from a profile so that its hooks are verified (T1) |
| A harness with a pure machine | For workflows only | The same for the coordination store (T2) |
| An event log to record | Dispatch and signal records are in memory | Event rows in the store (A3), export and reduction (T3) |
| A clock that tests control | `TestClock` and `YieldingClock` (`App/Tests/TestWaiting.swift`) | Used for the nudge, the timers of three days, and the wake breaker |
| CI that starts the app | Only `.github/workflows/interaction-counts.yml`, by label | An acceptance job for layer 3 (T1) |

### Done for a slice, accepted for a release

A slice is done when:

1. its transitions and invariants are in the machine tests (layer 1), when it changes a rule;
2. it adds or extends a named scenario (layer 2), and the **Verify** lines name it;
3. it has a stub scenario (layer 3), when it changes the delivery into a pane, the caller
   identity, the launch of an agent, or the behavior after a restart;
4. its CLI contract tests pass;
5. all scenarios of earlier slices still pass. No slice needs a real model to merge.

A release is accepted when:

1. the scenario pack of the release passes in layers 2 and 3;
2. one live run of the release scenario is recorded, and its differences from the scenario
   files are read and settled;
3. the agents did the complete acceptance of the release with real agents in an isolated
   instance, and the evidence is in the pull request or the record of the gate;
4. the person does the short list of the release by hand (mostly UI) and turns the switch on.

A checkpoint has the same order with a shorter list: its scenarios pass, the agents show the
real run, and the person looks.

Invariants that layer 1 checks after each event of each scenario:

- each open obligation has one party that must act;
- no Mission is completed while it holds an obligation;
- an action with old version numbers changes no state and makes no item;
- a repeated command gives the first receipt and makes no second effect;
- each item is delivered at least one time and changes its state one time;
- the count of live members is never more than the limit;
- no automatic action runs on a worktree that a Mission uses;
- a note makes no item and starts no turn;
- from D11a on, each event that ends a brief has one record that is "to write" or written, and
  no record changes after its write. (Before D11a no scenario expects a record. The count of
  record files is checked after the recovery of a "quit here" variant, not in the middle.)

## Releases

| Release | The person sees | Slices | Longest chain |
| --- | --- | --- | --- |
| 1 — Building blocks | An agent gives work to agents in new worktrees and ends its turn. The results come to it as lines. It accepts or returns each one. A restart loses nothing. | T1–T3, A1a, A1b, A2, A3, A4a–A4c, A5a–A5c, A6a, A6b, A9 | 8 slices |
| 2 — Ad hoc Missions | `prowl mission start --adhoc … --gate dev=prowl.review-loop` does in the product what the spike did with a script: a lead, members on demand, a review gate, a returned result. A Mission is a row in the sidebar, survives a restart, and keeps its worktree. | B1a, B13a, B1b, B1c, B2, B12, B3a, B4a, B5, B8, C3a, C3b | 6 slices |
| 3 — Teams that learn | A Mission that worked becomes a team with one command or one click, and starts again by its name. Members write notes that each member can read. Each brief leaves a record, and agents keep personal, project, and team facts. A new Mission of the team, with new sessions, does its work differently because of what the first one learned. | B14, C1, C7, C8, C5, D1–D3, D10, D11a, D11b | 5 slices |
| 4 — Mission surfaces | Each surface has one row for each Mission. Needs You has its full UI. Missions close and archive by themselves, limits are settings, and the phone shows Missions. | B6, B7, B9, B10, B11, B3b, B4b, B13b, D7, D8, D9 | 2 slices |
| 5 — Team definitions in depth | Candidates, not a promise: a team travels with a repository and binds its seats on each Mac, a seat can have a charter, a workflow role can be a seat, the editor makes a team, and Prowl has bundled teams. Memory has its Settings list and the tidy workflow. The scope is decided again after release 3. | C2, C3c, C3d, C4, C6, D4–D6 | 3 slices |
| At any time | — | A1c, A7, A8 | — |

**Size.** The first estimate came from the spike (S about 800 changed lines, M about 2,000, L about
3,700) and gave 34,000 lines for release 1. The real number is about 47,000 (additions and
deletions of its PRs, with the follow-up fixes): 1.4 times the estimate. About 33% is product code,
52% tests and scripts, and 16% documents and schemas. The follow-up PRs are about 4,000 of these lines.

The other releases have the same slices as before, so their estimates are multiplied by 1.4: release
2 about 37,000 lines, release 3 about 29,000, release 4 about 26,000, release 5 about 25,000, and
164,000 in total with release 1. The error is still large: the slices of release 1 are mostly CLI and
store work, and release 4 is mostly UI. More than half of the lines are tests. This is why the tests,
and not a reading of the code, accept the work. These numbers give no dates.

**The order of releases 3 and 4.** They have no slice in common and one dependency: the
timers of B3b archive Missions, so B3b needs the records of D11b (a record of a saved team is
in its store before the files of the Mission go). All other slices of
release 4 can run side by side with release 3. When only one can run, release 3 is first: "a
team gets better with use" is what this feature must prove, and release 2 already shows each
Mission as a row in the sidebar. B14, C1, D1, D2, and D3 need nothing after B1b and can start
during release 2, behind the switch of release 3; B14 is worth this, because the reviews of
release 2 then show who writes notes and who reads them.

**Release 5 has no fixed scope.** Its slices are the plan of 2026-12-20 for team definitions.
Before it starts, the person and the agents read what release 3 produced: which seats, shared
texts, and gates the saved teams repeat, what members wrote in notes and read in records, and
which facts they kept. That reading can change, split, or drop each slice of release 5. Nothing
in releases 1 to 4 depends on them, and nothing that a person needs for safety is only there:
the approval of a protocol text is in C7, and the list, the sync switch, and the delete of
records are in D11b. A candidate becomes a slice when more than one real Mission wrote the
same thing by hand. The reason is in the plan: capable agents with a shared
place and good commands organize themselves, and a template that is made before real use is a
guess.

A **checkpoint** (K1, K2, …) is a point inside a release where a named set of scenarios passes
for the first time. It is a place to stop and look, not a release. A **gate** (G1 to G5) is the
acceptance of a release. [slices.html](slices.html) shows the slices, their dependencies, the
checkpoints, and the gates as one diagram (Chinese).

## Release 1 — Building blocks

An agent gives work to agents in new worktrees and ends its turn. The results come to it as
lines, and it accepts or returns each one. A restart loses nothing. No Mission exists yet; each
command is useful alone.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| T1 | Stub agent and the acceptance runner | M–L | — | [Merged, #1255](003-stub-acceptance.md), [acceptance check on every PR, #1323](https://github.com/onevcat/Prowl/pull/1323) |
| A1a | `prowl worktree create` | L | — | [Merged, #1252][A1a-review] |
| A1b | `prowl worktree archive` | L | A1a | [Merged, #1253][A1b-review] |
| A2 | Messages to a working agent | S–M | T1 | [Merged, #1260](008-a2-agent-messages.md) |
| A3 | Coordination store and event log | M–L | — | [Merged, #1257](006-coordination-store.md) |
| T2 | Coordination harness and scenario files | M | A3, T1 | [Merged, #1262](009-coordination-harness.md) |
| A4a | Receipts of workflow steps, separate from dispatches | M | A3 | [Merged, #1264](010-workflow-step-receipts.md) |
| A4b | Tasks: IDs, more than one for each pane | L | A4a, T2 | [Merged, #1272](012-addressed-tasks.md) |
| A4c | Adjudication, facts, and versions | M | A4b | [Merged, #1275 and #1278](015-task-adjudication.md) |
| A5a | Inbox, pointer lines, and notify | M | A4c, A2 | [Merged, #1281, #1287 and #1289](017-inbox.md) |
| A5b | Questions | S–M | A5a | [Merged, #1293 and #1301](019-questions.md) |
| A5c | The nudge and excused obligations | M | A5b | [Merged, #1307 and #1310](022-nudges.md) |
| A6a | Durable agent identity and resume | M | A3 | [Merged, #1273 and #1279](011-a6a-agent-resume.md), [suspended agent fix, #1319](024-suspended-agent.md), [startup prompts, #1322 and #1325](025-resume-startup-prompt.md), [notice after a quit, #1326](028-stopped-agents-notice.md), [recovery counts, #1327](027-recovery-counts.md) |
| A6b | Items follow the agent; the digest | S–M | A6a, A5c | [Merged, #1314 and #1315](023-agent-redelivery.md), [interrupted tasks, #1324](026-interrupted-tasks.md) |
| T3 | Recorder and live acceptance | M | T2, A5a | [Merged, #1292, #1297 and #1312](018-t3-recorder.md) |
| A9 | Folder trust option for profiles | S–M | — | [Merged, #1258](007-a9-folder-trust.md) |

[A1a-review]: 004-worktree-create.md
[A1b-review]: 005-worktree-archive.md

Follow-up PRs that belong to no single slice: submission notices
([#1299](020-submission-notices.md)), review evidence ([#1304](021-review-evidence.md)), the decisions
in the live run (#1308), and the fixes from the pre-release audit and
the acceptance (#1333: drafts, the saved layout,
and [resume from the notice](028-stopped-agents-notice.md#update-2026-12-27-resume-from-the-notice)).

**Order.** T1 first: each later slice uses it. Then two lanes: A3 → A4a → A4b → A4c → A5a → A5b
→ A5c → A6b is the long chain; T2, A6a, and T3 run next to it. A1a, A1b, A2, and A9 are free.
The longest chain has 8 slices: A3 → A4a → A4b → A4c → A5a → A5b → A5c → A6b.

| Point | Name | After | What passes |
| --- | --- | --- | --- |
| K1 | The scaffold works | T1, T2 | `delivery-states` and `two-workers` (receipts that are saved and can be read; no notify yet) pass in the harness and with stubs, with their "quit here" variants. |
| K2 | The task loop | A4c | `task-and-workflow`, `two-tasks`, and `adjudicate` pass: several tasks on one pane, a workflow next to them, accept and return with versions. |
| K3 | The first recording | T3 | A live run of `two-workers` is recorded and replaces the hand-written scenario. An agent no longer blocks for a result. |
| G1 | Release 1 | A6b, T3, A1b, A9 | The full pack, the live run, and the list by hand. |

**State.** K1, K2, and K3 passed. G1 passed: release 1 shipped in v2026.12.27, and onevcat confirmed
the acceptance on 2026-12-28.

- Scenario pack: `acceptance-daily` passed on `main` each day from 2026-12-24 to 2026-12-27.
- Live: `make acceptance-live` passed with real agents before the release (#1333), and
  [011](011-a6a-agent-resume.md#spike-2-resume-after-a-quit-of-the-app) has the second spike of A6a.
- By hand: done by onevcat. It led to the resume buttons in the notice
  ([028](028-stopped-agents-notice.md#update-2026-12-27-resume-from-the-notice)).

**Acceptance of the release.**

- Scenario pack: `delivery-states`, `message-states`, `two-workers` (recorded live),
  `task-and-workflow`, `two-tasks`, `adjudicate`, `inbox-states`, `questions`, `nudges`,
  `resume`, and the "quit here" variants of each.
- Live: `two-workers` with one Claude Code worker and one Codex worker, and the second small
  spike of A6a.
- By hand: the person lets a coordinator of its own give two tasks, quits the app in the middle,
  starts it, and sees both results arrive.

### T1 — Stub agent and the acceptance runner

- **Scope.** A stub runtime, only in Debug builds. It is a small program that the app sees as an
  agent with the three inputs that the app uses today: the name of the program
  (`App/Sources/Infrastructure/AgentDetection/AgentClassifier.swift`), program status reports
  for its state (`App/Sources/Domain/AgentDetection/ProgramStatusEvidence.swift`), and a composer
  that the draft reader knows (`App/Sources/Domain/AgentDetection/AgentComposerAdapter.swift`). A
  profile can start it, so its turn signals are verified, as for a real runtime with managed
  hooks. The stub plays a script: for a line that Prowl types, it runs the scripted `prowl`
  commands as its own child processes (thus the caller identity is real), and it shows the
  scripted states: working, a permission prompt, a draft, a background job, a turn that ends
  with an error, an exit. The acceptance runner (`make acceptance`) starts an app instance with
  its own data folder, home, and socket (the recipe of `scripts/measure-interaction-counts.py`),
  makes panes with stubs, plays a script, can quit the app and start it again, checks the
  expectations, and keeps the logs. A CI job runs it for pull requests that change coordination
  code (`scripts/ci_test_scope.py` decides).
- **Out.** The scenario file format (T2). In this slice a script is a small file for one stub.
- **Verify.** Scenario `delivery-states`, with the commands of today: `prowl agents` shows the
  scripted state of each stub; `agents dispatch` reaches an idle stub and is refused for a stub
  on a prompt; nothing is typed into a draft; `agents wait --dispatch` returns the receipt that
  a stub sent. After a quit and a new start of the instance, the runner finds its panes gone and
  ends with no process and no file outside its temporary folder. The stub is not in a Release
  build.

### A1a — `prowl worktree create`

- **Scope.** `prowl worktree create <repository> [--branch] [--base] [--fetch]`. It uses the path
  of the UI
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeCreation.swift`), so the
  names, the copy rules, the location, and the setup script apply. It shows no sheet and does not
  change the selection or the focus. The success means that the first tab of the worktree exists.
- **Verify.** Scenario `worktree-create`. The returned `worktree.id` is accepted by `prowl create tab` at once. Errors are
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
- **Verify.** Scenario `worktree-archive`. A failed archive script leaves the worktree and
  shows no alert. After a success,
  `prowl create tab` refuses the ID, also after an app restart.

### A2 — Messages to a working agent

- **Scope.** `prowl message <target> --text -`. The readiness rule of `agents.input`: deliver
  to an idle or working agent; hold for a blocked agent or a draft. The line names the sender
  (`[Prowl] <sender>: …`). Held messages wait in memory until A3 exists, and are in the store after that. `agents
  dispatch` keeps its idle rule until A4b. In this slice the body is in the line; A5a changes
  the line to a pointer, and the contract is experimental until then. The receiver must not see such a line as an authority, so the
  skill text says that a message is information from a different agent.
- **Verify.** Scenario `message-states` with stubs: a message reaches a working stub and the
  command returns `delivered`. One time by hand: the same for a working Claude Code agent and a
  working Codex agent. A message for an agent on a permission prompt returns `queued`
  and arrives after the prompt is answered. Nothing is typed into a draft.

### A3 — Coordination store and event log

- **Scope.** SQLite at `~/.prowl/state/coordination.sqlite`, opened only by the app. A small
  store type with migrations. The first tenants: dispatch records (they survive a restart; the
  cap of 256 goes away) and held messages. Bodies are files in `~/.prowl/state/`: Prowl writes
  the file first, with a unique name, and commits the rows after that. **Each transition writes
  one event row** (what changed, who caused it, the numbers of the records); this log is the
  source for `mission log`, for recordings, and for the invariant checks. One app process owns
  the state of a data folder. A second instance warns that receipts are temporary, keeps the
  existing in-memory dispatch and workflow behavior, and disables features that need durable
  coordination. Only the owner runs recovery. A dispatch pending when the owner quit becomes
  **interrupted**: its agent process is gone. This state is not final (A6a can resume it), but
  `agents wait --dispatch` ends at once with a structured error that names it, and
  `dispatch-abandon` accepts it. The slice selects the SQLite wrapper and records the reason.
- **Out.** Any table for Missions.
- **Verify.** A dispatch that was pending at the quit is in the store after the restart, and
  `agents wait --dispatch` on it returns the interrupted error and does not wait. A completed
  dispatch returns its receipt after the restart. A migration test opens a version 1 file with
  version 2 code. A second instance on the same data folder interrupts no dispatch of the first
  one. A write that fails after the file and before the commit leaves no record. The store is
  not in `~/.prowl/config/`.

### T2 — Coordination harness and scenario files

- **Scope.** The rules of the coordination store as one value-type machine (an event goes in,
  effects come out), and a harness that interprets the effects against a real store in a
  temporary folder, with fake launch and delivery boundaries and a test clock. The scenario file
  format of this plan, with a README next to the files (the model is
  `App/Tests/Fixtures/AgentScreenDetection/README.md`). The invariant checks run after each
  event. The harness can stop after each write and open the store again, so each scenario also
  runs as a set of "quit here" variants. The stub of T1 plays the same file. Each later slice
  adds its rules to the machine and its scenarios to the set.
- **Verify.** Scenario `two-workers`, written by hand (T3 replaces it with a recording): a
  coordinator gives two dispatches, and each receipt is in the store and is returned by
  `agents wait --dispatch`. (A5a adds the part in which the coordinator ends its turn and
  Prowl wakes it.) It passes in the harness and with stubs. Each "quit here" variant ends in a
  state that passes the invariants. The tests of A2 and A4a that came before this slice get
  their scenario files here or in A4b.

### A4a — Receipts of workflow steps, separate from dispatches

- **Scope.** The receipt of a workflow step becomes a record of its own. Today it is the
  pending dispatch of the pane: admission refuses a pane with one (`DISPATCH_PENDING` in
  `App/Sources/CLIService/WorkflowRunAdmission.swift`), the wait of a message step fails on one
  (`App/Sources/CLIService/WorkflowRoleWaitPolicy.swift`), and `workflow deliver` finds its step
  through it (`App/Sources/CLIService/WorkflowRuntimeCoordinator.swift`). After this slice an open
  dispatch does not block a run or a step, and neither can complete the other. A pane still
  holds one dispatch and belongs to one run at a time (`PANE_BUSY`). This slice changes the core
  path of workflows and nothing else, so that a regression has one cause.
- **Verify.** In the workflow harness of today (this slice does not need T2; A4b adds the same
  cases as the scenario file `task-and-workflow`): an agent with an open dispatch starts Review
  Loop from its own pane and delivers each step; a dispatch that arrives between two steps
  does not stop the run; `dispatch-complete` does not complete a workflow step, and `workflow
  deliver` does not complete a dispatch. All workflow tests of today pass with no change.

### A4b — Tasks: IDs, more than one for each pane

- **Scope.** A dispatch becomes a task with a short ID and an assignment number. `prowl task
  read <id>`, `prowl task done|fail <id>`. A pane can hold more than one task. `agents dispatch`
  no longer needs an idle target (the delivery rule of the plan). Each completion names the task
  and the assignment; the text that a launch gives to an agent
  (`App/Sources/Domain/AgentProfile/AgentProfileLaunchPlan.swift`) teaches the command with the
  ID. `agents dispatch-complete` with no ID stays for an agent that has one open task and the old
  protocol; in each other case it is refused with the list of tasks. The receipt that
  `agents wait --dispatch` returns does not change.
- **Verify.** Scenario `task-and-workflow` (the cases of A4a as a scenario file). Scenario
  `two-tasks`: two tasks on one pane complete in any order with correct receipts. Variants: the answer to `task done X` is lost and the command is sent again, with
  and without an ID, while only Y is open: X gives its first receipt, and Y is not completed. A
  task that arrives in a working turn starts no second turn. `agents wait --dispatch` still
  works for the recipes in the `prowl-cli` skill.

### A4c — Adjudication, facts, and versions

- **Scope.** `prowl task accept <id>`, `prowl task return <id> --reason -`, `prowl task cancel
  <id>`, `prowl task move <id> --to <pane>`, and an option that names the task that a new task
  serves, with the legal actions of the obligation table. The version rule of the plan: each
  submission has a number, `task read` gives the current numbers, and accept, return, and move
  send them back; an action with old numbers changes nothing and answers with the current
  summary. Adjudication is optional for a task outside a Mission: nothing waits for it. A third
  return fails with a clear error (the path up the tree comes in B2). A return to an agent that
  is gone changes nothing and names `task move` and `task cancel` (A6a adds the resume). Prowl
  adds measured facts to each submission: the head commit of the worktree and the count of files
  with changes that are not committed. `task read` of a submitted task shows them first. The
  transitions are in the machine of T2, and `dispatch-complete` and `dispatch-abandon` use them;
  for a task outside a Mission, `dispatch-abandon` keeps the authority of today.
- **Verify.** Scenario `adjudicate`: only the party that gave a task can accept, return, move, or
  cancel it; a returned task keeps its ID, and its second submission has the number 2; a `fail`
  cannot be accepted. Variants: an accept that names submission 1 after submission 2 arrived
  changes nothing; two parties adjudicate at the same time and one wins; the same accept sent
  two times gives one effect. A submission from a worktree with a changed file shows the count.
  After the pane of the holder closed, a return changes nothing, and a move gives the same task
  ID to an agent in a second pane; a late `task done` of the first holder is refused.

### A5a — Inbox, pointer lines, and notify

- **Scope.** `--notify` on `agents dispatch` and on a prompted `create`: when the task is
  submitted or fails, Prowl writes a notice to the inbox of the caller and types one line.
  `prowl inbox`, `prowl inbox read <id>`. Item states: queued, delivered, read. Items for one
  target in a short time go as one line. Each line carries the item ID, and the sender that
  `inbox read` shows is the one that Prowl identified. An item has a wake flag: a notice that
  needs no action ("accepted") starts no turn and goes with the next line. `prowl message` (A2)
  becomes an item: the line is a pointer and the body is in the inbox. An item that needs an
  action and is not read is delivered one more time when the turn of the receiver ends. The
  delivery has three results (not inserted, inserted and not submitted, submitted,
  `App/Sources/CLIService/AgentPromptDelivery.swift`), and the store cannot commit together with
  a key press: the aim is "delivered at least one time, state changed one time". After a quit
  between the key press and the saved state, Prowl sends the same item ID again; when the person
  changed the draft before the key press, Prowl presses nothing.
- **Verify.** Scenario `two-workers`, with the part that T2 left out: a coordinator starts two
  workers with `--notify`, ends its turn, and gets one line for each submission with no
  `agents wait`. Scenario `inbox-states`: a
  line that `prowl send` types with a made-up ID has no item, and `inbox read` fails; a notice
  for an agent on a prompt waits; an item
  that arrives in a working turn and is not read is typed one more time after that turn, with
  the same ID. Variants: a quit at each of the three delivery points gives one read item.
  In `adjudicate`, an "accepted" notice for an idle worker starts no turn and the old holder
  gets a notice when a task moves. `agents wait --dispatch` still works.

### A5b — Questions

- **Scope.** `prowl message --ask` makes a question, and `prowl message --reply <id>` answers
  it. `--task <id>` names the task that the question is about. A question can be forwarded to
  the party above and withdrawn, and it ends by the rules of the plan (answered, withdrawn, no
  answer). Outside a Mission the party above an agent is the giver of the task that the question
  names; a question with no task cannot be forwarded. "No answer" counts only turns that end
  after the question was delivered: a question that waits behind a prompt or a draft does not
  start the count.
- **Verify.** Scenario `questions`: an answer reaches the sender and starts a turn; a forwarded
  question gives the first sender no "no answer"; after a withdrawal, an old line shows the
  current state; when a task is cancelled, its open question leaves the inbox of the receiver; a
  reply after "no answer" arrives as a plain message. A question to an agent on a prompt gets
  no "no answer" while it waits there.

### A5c — The nudge and excused obligations

- **Scope.** The nudge of the plan: when the turn of an agent ends, Prowl looks at each
  obligation of that agent, sends one nudge for those that are not excused, and later one notice
  to the party above. The rules for excused obligations and their links. Open background work is
  the idle veto of [064](../064-agent-completion-signals/000-plan.md) for child work and shell
  jobs. A turn that ends with an error of the runtime uses no nudge (as far as the runtime shows
  it; the slice records what each runtime shows). The end events of a turn are counted one time
  for each session and turn. Outside Missions, the nudge for a held task or a submission applies
  only to tasks with `--notify`: a different giver did not ask for lines in its pane
  ([022](022-nudges.md)). A task without it still excuses the task that it serves.
- **Verify.** Scenario `nudges`, with the cases of the plan: an agent that ends its turn with a
  shell job in the background gets no nudge until the job ends; a coordinator that has a task of
  its own, gives a task to a worker, and ends its turn gets no nudge for its own task; a
  coordinator that has the submission of worker A and waits for worker B gets a nudge for A
  only; an agent that asks and ends its turn gets no nudge, and when the receiver ends its turn
  with no reply, the receiver gets a nudge and after that the sender gets "no answer"; an agent
  with tasks X and Y that gave a task for X to a worker gets a nudge for Y only; a background
  job does not stop the nudge for a submission that waits; a plain message changes nothing.

### A6a — Durable agent identity and resume

- **Scope.** A record for each agent that Prowl starts from a profile: profile ID, runtime,
  native session ID, worktree, last pane. The record survives the pane and the app restart.
  Show [outstanding task counts](027-recovery-counts.md) for gone and suspended agents.
  Only live agents count toward the roster size.
  `prowl agents resume <agent>` starts the profile again with the resume flag of the runtime
  (Claude Code and Codex first; `App/Sources/Domain/AgentRuntime/AgentRuntimeAdapter.swift` gets
  a resume intent). A dispatch that A3 marked interrupted becomes active again. Before this
  slice starts, a second small spike tests what the first one did not: the resume of a real
  Claude Code session and a real Codex session after a quit of the app, with the stand-in
  script; its record is an amendment of this entry ([011](011-a6a-agent-resume.md#spike-2-resume-after-a-quit-of-the-app)).
- **Verify.** Scenario `resume`: close a pane, resume the agent, and its interrupted dispatch is
  active in the new pane; the same after a quit and a start of the instance. A runtime with no
  resume support returns a clear error. One time by hand for Claude Code and Codex: the resumed
  agent has its old conversation.

### A6b — Items follow the agent; the digest

- **Scope.** Open tasks and inbox items follow the agent to its new pane, and items that need
  an action and are not read are delivered again. Wait for the resumed agent to appear
  in the roster before retrying delivery. Its session hook can arrive first (see [017](017-inbox.md)).
  The digest of the plan: after each resume and
  each new session, one item that lists what the agent must adjudicate, what it must answer, and
  what it holds, with no line for an excused obligation; a read item stays read. Prowl checks
  the state before it delivers. After a resume, the agent gets a new pointer with the new
  assignment of each task that came back, and the answer of `agents resume` names those
  dispatches (011). The digest also lists [interrupted tasks the agent gave](026-interrupted-tasks.md),
  including tasks without `--notify`. (B1a makes `agents resume` refuse a member of a Mission.)
- **Verify.** Scenario `resume`, more variants: a queued item is delivered to the new pane; an
  item that was delivered and not read before the quit is delivered again; a coordinator that
  read a submission and quit before it adjudicated gets a digest that names the submission; an
  agent that read a question and quit before it answered gets a digest that names the question;
  a task that the person cancelled while the app was closed is not in the digest. A runtime
  with no resume names `task move` (A4c), and the move works.

### T3 — Recorder and live acceptance

- **Scope.** `prowl events export` (experimental) gives the event rows of one run with the
  commands and answers of each agent. A script reduces an export to a scenario file (IDs to
  ordinal names; no times, paths, or bodies). `make acceptance-live` runs the scenario of a
  release with real profiles and records it. The slice decides how a live run uses the sign-in
  of the real profiles and still keeps its coordination state away from the data of the person.
  A report compares a new recording with the scenario file from the last one: the commands that
  each agent sent, in order.
- **Verify.** A live run of `two-workers` with one Claude Code worker and one Codex worker gives
  a recording. Its reduced file replaces the hand-written one and passes in the harness and with
  stubs. A second live run gives a report that is empty or lists each difference.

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

## Release 2 — Ad hoc Missions

The product does what the spike did with a script: an ad hoc team with a lead, members on
demand, and Review Loop as a gate. A Mission is a row in the sidebar, survives a restart with
its coordinator, and keeps its worktree. The experiment switch goes on at the end of this
release.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| B1a | Mission core and ad hoc teams | L | A1a, A6b | [In review: #1338, #1342](029-b1a-mission-core.md) |
| B13a | The worktree guard | S–M | B1a, A1b | [In review: #1340](030-b13a-worktree-guard.md) |
| B1b | Mission boundaries | M | B1a, A9 | [Merged, #1339, #1343, #1350, #1351](031-mission-boundaries.md) |
| B1c | Member sessions | M | B1b | [#1345; part 2 in review](034-member-sessions.md) |
| B2 | Reports and Needs You (data, CLI, minimal list) | M–L | B1b | [In progress](032-reports-and-needs-you.md) |
| B12 | Resume a tree after a restart | M | B1c, B2 | [Done](037-resume-tree.md) |
| B3a | Close and reopen | M | B1c, B2, B13a | [#1359 and #1367](035-close-and-reopen.md), [history data](043-recently-closed-missions.md) |
| B4a | Pause, wake breaker, blocked panes | M | B1c, B2 | [In progress](038-mission-pause.md) |
| B5 | Mission summary and sidebar rows | M | B1c, B2 | [In review](036-mission-summary.md) |
| B8 | Reminders inside a Mission | M | B5 | [In review](039-mission-reminders.md) |
| C3a | Gate attempts: record, run, queue, recovery | M–L | B12, B4a, B3a | Planned |
| C3b | Gate verdicts and gates for ad hoc teams | M | C3a | Planned |

**Order.** B1a → B1b → B1c → B12 → C3a → C3b is the long chain. B2 runs next to B1c. B13a, B3a,
B4a, and B5 → B8 run next to the chain after B1a or B2; C3a waits for B3a and B4a too. The longest chain has 6 slices: B1a →
B1b → B1c → B12 → C3a → C3b.

| Point | Name | After | What passes |
| --- | --- | --- | --- |
| K4 | The first Mission | B1b, B13a | `adhoc-mission`, `manual-start`, `boundaries`, and `merged-while-working` pass. The person decides when to ship the separate Release switch (off by default). |
| K5 | Safe after a restart | B12 | `restart-tree` passes with a real quit of the instance. |
| G2 | Release 2 | C3b, B3a, B8 | The full pack and `the-spike`, recorded live. The experiment switch goes on. |

**Acceptance of the release.**

- Scenario pack: `adhoc-mission`, `manual-start`, `merged-while-working`, `boundaries`,
  `member-sessions`, `reports`, `forced-result`, `restart-tree`, `close-reopen`, `pause`,
  `message-loop`, `blocked-member`, `gate-run`, `the-spike` (recorded live). Two checks need
  slices that do not depend on each other and are here for that reason: `restart-tree` with a
  Mission that was paused before the quit (B12 and B4a), and the summary of B5 computed from
  each real state of the pack and not from fixtures.
- Live: `the-spike` with Claude Code and Codex members and a Pi reviewer; one run with a child
  Mission.
- By hand: the person starts an ad hoc team for a small real change, answers one question in the
  minimal Needs You list, quits and starts the app in the middle, merges the pull request while
  the Mission is open, and closes the Mission.

### B1a — Mission core and ad hoc teams

- **Scope.** Tables for Missions and members; the events are those of A3. The experiment switch
  of the rules: with the switch off, no Mission command and no Mission UI exists. `prowl mission
  start --adhoc --seat <seat>=<profile>… [--worktree | --new-worktree …] [--brief -]
  [--protocol -]`, `prowl mission status`, `prowl mission log`, `prowl mission assign <seat|member>`, which starts a seat
  on demand, and `prowl mission report --kind result`, which is the only way to submit the brief
  (no temporary command form; B2 adds the other kinds). Members get names (`lead`, `dev-1`). The
  parent is the caller, or the person. An agent that is in no Mission becomes a coordinator on
  its first start: Prowl saves its identity (A6a), and refuses the start when it cannot. A
  Mission that the person starts with no brief gets the empty brief of the plan. The Mission
  saves which worktree it started in. The limits for depth, members, and live members apply
  from this slice, with fixed defaults. The protocol text of `--protocol` is for this Mission only: Prowl
  freezes it at the start and gives the same text to each member, also to one that starts
  later. Until the person approves the switch at K4, it exists only in Debug builds and in the acceptance
  runner. A member launch gives the charter and waits; it makes no task of its own. Each member gets a short protocol card with the charter: the commands of its
  seat that exist (read a task, submit, message), the rule that it uses no other `prowl` command
  on other panes, and the rule that a request for work is a task and not a message. The card
  goes with the system prompt option of the runtime where one exists (Claude Code
  `--append-system-prompt-file`), so that it stays after a context compaction; other runtimes get
  it as the first text, and each line that Prowl types names the command that prints it again. A
  member needs no skill in its home. A member whose pane closes is "gone", and the party that
  gave its open tasks gets one notice. At launch, each Mission that was running becomes
  interrupted, so a restart never leaves a Mission that looks alive with no process (B12 adds
  the resume). `prowl agents resume` refuses a member, and `prowl task move` refuses a brief.
- **Out.** The policy for member panes (B1b). Resume, replace, and dismiss of a member (B1c).
  Progress and question reports, and Needs You (B2).
- **Verify.** Scenario `adhoc-mission`: an agent starts an ad hoc Mission in a new worktree, the
  lead assigns two tasks to a seat that starts on demand, `mission status` shows members and
  tasks, the lead sends the result, and the parent accepts it. `mission log` shows each
  assignment, delivery, read, and submission with its time. A member that got only its charter
  holds no task. A fourth level of Missions, a seventh member, and a 21st live member are
  refused. Scenario `manual-start` (a team with no developer seat): the person starts the team
  with no brief and types into the pane of the lead; the lead sends a result; the person returns
  it and then accepts the second one: one brief, two submissions, one accept; work after that is
  a new brief. After a quit and a start, the Mission is interrupted. With the switch off, `prowl
  mission` fails with an error that names the switch.

### B13a — The worktree guard

- **Scope.** The worktree guard of the plan, in the worktree lifecycle
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeLifecycle.swift`), so that
  each path asks it: the sidebar, the cleanup sheet, `prowl worktree archive` (A1b), and the
  action after a merged pull request
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+GithubIntegration.swift`). While
  a Mission that is not closed uses a worktree, an automatic action does not run, an action of
  the person shows the Missions, and a CLI command fails with the list. In the other direction:
  a start, a reopen, and a resume are refused on a worktree that is in an archive or a delete.
  The check and the registration of the use are one serial step. Until B3a, the only way to end
  the guard is a minimal forced close that the person does in the app: the dialog of the guard
  lists the Missions and has the action. No CLI command does it, also not for a short time
  (the plan: a forced close is an action of the person). The tests end a Mission through the
  machine and the acceptance runner. The Release switch is a separate decision at K4.
- **Verify.** Scenario `merged-while-working`, for Archive and for Delete, with a check of the
  files on the disk and of the archive script: a pull request that merges while a Mission works,
  is interrupted, or waits for its parent changes nothing. The two orders "start first" and
  "cleanup first" on one worktree: one of them wins, never both. `prowl worktree archive` fails
  with the list of Missions. After the worktree was deleted and a new one was made at the same
  path, the old Mission does not resume there. An agent has no command that ends the guard:
  `prowl mission close --force` does not exist.

### B1b — Mission boundaries

- **Scope.** The policy table of the plan ("Who can speak to whom"), in one place that each
  path uses, with the sender and the target as its input: `prowl send`, `prowl key`, `prowl
  agents dispatch` and `agents.input` (one handler today,
  `App/Sources/CLIService/AgentDispatchCommandHandler.swift`), `prowl message`, tasks, `prowl
  create`, the source and roles of `prowl workflow run`, and the paths of a workflow that act
  for a role (a delivery by the person, Relaunch Role). A pane has the identity of its maker.
  The person-only actions of the plan are not CLI commands. The connection of Remote Mirror is
  the person; the same socket command from an agent is not. A coordinator is not a member: its
  pane and its messages to agents in no Mission keep the behavior of today. The member token of
  the plan for a caller that the process ancestry does not show, and the check that a Codex
  member runs with no shared daemon. `prowl close` from an agent on the pane of a member follows
  the command table of the plan. A pane that a member starts through a workflow is registered
  with the Mission at once: it counts for the limits, and a start that fails gives the place
  back. Before `mission start` launches members, it checks each seat: when the profile of a seat
  can stop on a folder trust prompt in the target worktree (A9 data), the start response says
  so.
- **Verify.** Scenario `boundaries`. Refused: a message from a member to a member of a different
  Mission, to an agent in no Mission, and to a coordinator that is not its parent; `send`,
  `agents dispatch`, `agents.input`, and a workflow role from an agent outside the Mission into a
  member pane; `prowl create --profile` from a member; a caller that Prowl cannot identify; a
  member that makes a shell pane and types `prowl task accept` into it. Allowed: the same text
  from the person and from the phone; `prowl workflow run` of a member on its own pane, with all
  its steps; an agent in no Mission to a coordinator. With the 20th live member, a workflow of a
  member cannot start a 21st pane. With test doubles for the caller: a token of member 1 from
  the pane of member 2, a token of an earlier launch, and a token from the shared Codex daemon
  are refused. One time by hand: a Codex profile in a Mission completes a task.

### B1c — Member sessions

- **Scope.** `prowl mission assign <member> --new | --resume`, `prowl mission dismiss <member>`, and
  `prowl task move --to <seat|member>`. The session rules of the plan: the lead decides for each
  assignment; tasks and items belong to the member and not to the pane. The notice to the parent
  when the lead is gone, and the start of a new or resumed lead by the parent or the person. The
  dismiss rules of the plan.
- **Verify.** Scenario `member-sessions`: close the pane of a member with an open task and an unread item: the lead gets one
  notice, and after `--resume` the task is open and the item is delivered. Close the pane of the
  lead: the parent gets one notice, the members continue, and the resumed lead gets the
  submissions that arrived. A member with a held task is not dismissed; with force, the task is
  cancelled and no command opens it again. A member whose submission waits for the lead is
  dismissed with no force; a return of that submission then changes nothing, and a move to a second
  member gives it the task. Dismissed and gone members do not count as live.

### B2 — Reports and Needs You (data, CLI, minimal list)

- **Scope.** `prowl mission report --kind progress|question`, `prowl mission reply`. A question
  can name a task (`--task`) and has a kind: "the party above must judge" or "the person must
  approve"; the second kind goes to the person from each depth. Only the lead reports. Prowl
  refuses a `result` report while the Mission has open work (the definition of the plan);
  `--force` sends it, and the submission then lists what was open. The accept of a result makes
  the same check again and is refused with the list; a new task in the Mission after the report
  makes the report old. The facts of A4c on the submission also name the members that work. The
  third return goes up the tree as a question (the plan). Needs You items in the store:
  questions and results for the person, and a third return at the root. B4b adds requests. Each kind has
  its answers, and an item stays open until it is answered. A system notification for each new
  item. A minimal list in the bell popover with a reply field and the answers as buttons; each
  button sends the version numbers that the list showed. B10 makes the full UI.
- **Verify.** Scenario `reports`: a question from a lead reaches its parent agent as one line;
  the parent sends it up; the person replies and the reply returns to the lead; the same when
  the parent is in a turn. A `result` report is refused while a task is not settled, while a
  member works on a message of the lead, and while a member has an unread message; it is sent
  with no force directly after the lead accepted the last task. Scenario `forced-result`: the
  lead forces a report while a member works; the accept of the parent is refused with the list;
  after the member submits and the lead settles it, the accept works. Variants: the lead gives a
  new task after the report, and an accept from an old notice changes nothing. A third return
  in a child Mission reaches the lead of the parent Mission as a question, and no Needs You item
  exists. The parent of a child question forwards it to the person and ends two turns: the child
  gets no "no answer". An agent that did not give a task cannot cancel it with
  `dispatch-abandon`.

### B12 — Resume a tree after a restart

- **Scope.** **Resume** (`prowl mission resume`, the sidebar row when B5 exists) starts the
  coordinator of a tree first, then each Mission from the top down, each member with its
  session, and delivers the queue and the digest of A6b. A task that was working gets one line:
  it was interrupted; continue. The rules of the plan for a runtime with no resume, for the
  limits, and for a start that fails. The person can make an agent pane the parent of a Mission
  whose parent is gone ("adopt"); this is an action of the app, not a CLI command. A resume does
  not end a pause of the person.
- **Verify.** Scenario `restart-tree`, with a real quit of the instance: a coordinator and a
  Mission with two members; quit in the middle of a task; start; resume; the Mission reaches its
  `result` report and the coordinator accepts it. A submission that arrived before the quit and
  was read but not adjudicated is in the digest of the lead. A member whose session cannot be
  resumed continues its task in a new session. A coordinator that the person started again by
  hand in a new pane is refused as a parent until the person adopts it. (The variant with a
  Mission that was paused before the quit needs B4a and is in the pack of G2.)

### B3a — Close and reopen

- **Scope.** States completed and closed. `prowl mission close` and `prowl mission reopen` with
  the rules of the plan: without force, close changes nothing and lists the tasks that are not
  settled, the open questions, the child Missions that are not closed, and the panes that the
  close protection of `prowl close` protects. A forced close is an action of the person; it
  closes the child Missions first. Close dismisses all members and closes the panes of the
  Mission. Reopen follows the rules of a start: the limits, the one Mission of a worktree, and
  an error when the worktree is gone or is a different one.
- **Verify.** Scenario `close-reopen`: reopen starts each member with its session; when they do
  not all fit in the limit, it starts none. A close with a protected pane or an open child
  Mission fails with the list. A forced close with an open question to the person removes the
  item from Needs You. After the close, the guard of B13a holds nothing.

### B4a — Pause, wake breaker, blocked panes

- **Scope.** **Pause All Missions** in the menu of the Active Agents panel and the Command
  Palette, and the pause of one Mission, with the pause rules of the plan; the reason of a pause
  is saved. The wake breaker: Prowl saves, for each automatic wake, the obligation behind it and
  if the state changed after it; a Mission with many wakes and no change pauses, and the person
  gets one item. A pane of the Mission that is blocked on a prompt produces one notice to its
  lead and makes the Mission "needs you". A turn that ends with an error of the runtime makes
  the Mission "problem" (A5c gives the signal).
- **Verify.** Scenario `pause`: a paused Mission delivers nothing, a turn that runs continues,
  and the queue goes out after the pause. Scenario `message-loop`: two members that answer each
  other with no change of a task reach the breaker; the Mission pauses and one item exists.
  Scenario `blocked-member`: a stub on a permission prompt gives the lead one notice, and the
  other members continue and submit.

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
- **Amendment, 2026-12-29.** A task over the return limit is not a problem. B2 made it a question to the party above, so
  the Mission is "needs you" when the person has it, and "waiting" when an agent has it.
- **Amendment, 2026-12-30.** From the acceptance by onevcat: the rows of Missions and agents below the worktree rows go
  away. Missions have their own page in the sidebar ([045](045-missions-sidebar-and-coordinator.md), B15), and a
  worktree row keeps one mark. The summary of this slice does not change.
- **Verify.** Unit tests for the roll-up order and each reason line, computed from the final
  state of each scenario of release 2 and with fixtures for the states that later slices add. A click on a member row
  focuses its pane. State is text and shape, not color only. The order of worktrees and the
  worktree hotkeys do not change.

### B8 — Reminders inside a Mission

- **Scope.** The reminder rule of the plan: a turn of a member in which the person submitted no
  text is not marked Done when it ends, and no bell, Dock badge, or move of the worktree occurs.
  When the person submitted text in the pane at any time in the turn, the behavior of today
  applies. New reminder events: a Needs You item (system notification, Dock badge) and a member on
  a permission prompt (the Mission needs you; one reminder, not one for the pane and one for the
  Mission). A member that waits shows "waiting" with its reason, not Done. A coordinator that ends
  its turn while it waits for a child Mission shows "waiting" too.
- **Verify.** Scenario `adhoc-mission` produces no notification and no unread mark from its
  first task to its result. Text that the person types into a member pane produces the usual Done reminder,
  in an idle pane and in a turn that a delivery started. A delivery that arrives in a turn of the
  person does not remove the Done reminder.

### C3a — Gate attempts: record, run, queue, recovery

- **Scope.** The record of a gate attempt (the plan): the key is the task, the submission, and
  the attempt; Prowl saves it before the workflow starts. After `task done` on a seat with a
  gate, Prowl starts the workflow with the member as its source and types the first step. The
  task cannot be accepted or returned until the attempt ends. Gates of one member run one after
  the other. `prowl task gate <id> --retry | --cancel`; `prowl workflow cancel` on a gate run
  follows the command table. A member in a gate gets its items with no hold. The panes of the
  gate belong to the Mission: they count for the limits, a prompt in them sends the notice of
  B4a, a run that needs attention makes the Mission "needs you", a pause holds the next step,
  a plain `mission close` is refused with the gate in its list, and a forced close of the
  person stops the gate and closes them (B3a). The notifications of the run go through
  the Mission. An attempt whose verdict is not saved protects its workflow run from the cleanup
  of the history; at launch Prowl first reads the record of the run and then cleans. In this
  slice the notice of a gate says only how the run ended; a test sets the gate of a seat (C3b
  adds the command option).
- **Verify.** Scenario `gate-run`, with a stub reviewer and a small test workflow: a submission
  reaches the lead only after the workflow ends; `task accept` before that is refused; a message
  of the lead reaches the member in the middle of the gate; two submissions of one member run
  two gates, one after the other; `mission close` while a gate runs is refused with the gate
  in its list, and a forced close of the person stops the run and closes the reviewer pane. Variants with a real
  quit: in the middle of a gate → "no verdict: interrupted" after the resume, and `--retry` runs
  it again; after the end of the workflow and before the notice → one notice; then four days on
  the clock before the start → the result is still there. A refused start (the live limit), then
  a retry: the submission stays, and both attempts are in the record.

### C3b — Gate verdicts and gates for ad hoc teams

- **Scope.** The verdict of a gate. A workflow has no general final verdict, so a gate names the
  values that it reads from the finished run; for Review Loop these are `state.outcome` and the
  `summary` delivery (`App/Resources/workflows/review-loop.pwlworkflow/workflow.yaml`). The rules
  of the plan: the verdict in the headline, the gate summary before the report of the member,
  new facts after the gate, the reviewed version and its coverage, the mapping of Review Loop
  verdicts (`needs user decision` is a question to the lead). Prowl measures the worktree when
  the run sets the verdict value, when the gate ends, and at the adjudication: Review Loop
  writes its summary after the last review, so the end of the gate is not the time of the
  review. `prowl mission start --adhoc …
  --gate <seat>=<workflow>` sets a submit gate for an ad hoc team. With this slice the product
  does what the spike did.
- **Verify.** Scenario `the-spike`, recorded from a live run with a Claude Code lead, a Claude
  Code or Codex developer, and a Pi reviewer: the lead assigns, the developer submits, Review
  Loop runs, the lead gets the verdict in the line, the parent returns the first result and
  accepts the second one. Variants: `needs user decision` makes a question for the lead and no
  Needs You item; a file that changes after the review, with the same head commit and the same
  count, shows "coverage not verified", and the accept needs a reason; a review that ended on a
  clean commit shows that commit as reviewed; the review ends on the clean commit A, and a
  second writer commits B before the summary step ends: the tree is clean at both times, the
  submission shows A as reviewed and B as the version at the end of the gate, and the accept
  needs a reason or a new gate run.

### The Missions page and the coordinator

Added on 2026-12-30 from the acceptance of release 2 by onevcat. The design is
[045](045-missions-sidebar-and-coordinator.md).

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| B15 | The Missions page: list, order, marks | M–L | B5 | Done |
| B16 | Buttons in the open row | M | B15 | In review |
| B17 | Recently Closed | S–M | B15, [043](043-recently-closed-missions.md) | Planned |
| B18a | The folder of the coordinators | S | — | Merged |
| B18b | The coordinator: record, start, card | M | B12, B18a | In review |
| B19 | New Mission: the sheet and the states after the start | M | B15, B18b | Planned |
| B20 | The coordinator asks the person | S–M | B18b | In review |
| B21 | The description of a profile | S | B19 | In review |

**Order.** B15 and B18a start at the same time. B16, B17 and B19 come after B15 and are free of each other; B19 also
needs B18b, and B20 and B21 come after B19. The planned close in a row uses the automatic close of
[046](046-mission-close-timers.md) (the early part of B3b, which uses `044-mission-activity.md`). The reason "Closed when the pull request merged" waits for the close after a
merge. See [047](047-mission-report-pull-request.md) for delivery evidence and [048](048-mission-close-after-merge.md)
for the close.
Neither holds a slice: B16 and B17 show what the store has.

#### B15 — The Missions page: list, order, marks

- **Scope.** The tabs and the two pages in `App/Sources/Features/Repositories/Views/SidebarListView.swift`; the rows,
  groups and order of 045; the marks of worktrees, folders and workspaces with the jump; the empty list without a
  button. `MissionRow` gets the time of its last event, its parent and its place in the order, all computed outside of
  the views. A coordinator that exists today is a root with its name and its Missions. The rows below the worktrees
  (`SidebarMissionRowsView`) go away, and their buttons (the recovery of the lead and **Choose a New Parent…**) move to
  the open row of the page. First a small spike: a vertical scroll in a horizontal page change on macOS, with a
  trackpad and a mouse; if SwiftUI cannot do it well, use AppKit for the page change. First pull request: the order and
  the groups with their tests, and no change of the UI.
- **Verify.** Unit tests: each part of the order, equal times, a pause of the person and an automatic one, a closed
  group with an urgent row, three levels, a Mission that starts or closes during a move of the pointer, and the number
  of the tab. Reducer tests: the saved page, the jump from a mark, the command that shows a worktree, a click with and
  without a lead, and the end that becomes seen. The order of worktrees and their hotkeys do not change. By hand in a
  Debug build: the list of 045.

#### B16 — Buttons in the open row

- **Scope.** The buttons of 045 with the commands that Needs You, Active Agents and the Command Palette use today. The
  text of the result or the first line of the question in the open row. **Close Mission** in the context menu. The
  recovery of the lead and **Choose a New Parent…** are there since B15. A second pull request adds the planned date
  and **Keep Open 3 Days**, and with them the automatic close starts. It also takes the pause of all Missions out of
  the text of each row.
- **Verify.** Accept and Return with an old version send nothing. A failed result and a result with open work have no
  Accept. A paused Mission with a result and no lead has all three groups of buttons. An individual pause stays after
  **Resume All**. Close asks when the lead of a completed Mission works again. A decision in the row ends the item in
  Needs You, and the reverse. Scenarios `reports`, `pause`, `close-reopen` and `restart-tree` with a click in a Debug
  build.

#### B17 — Recently Closed

- **Scope.** The section, its pages, **Reopen**, **Show Log** and **Copy ID**, with `closedMissions(before:limit:)`,
  `closedMissionEvents(_:after:limit:)` and `reopenInApp(_:)` of 043.
- **Verify.** Nothing reads the history before the section opens. More than 20 closed teams, a team that closed two
  times, a worktree that is gone, a refusal that leaves the Mission closed, a lead that does not start and leaves it
  interrupted, a partial reopen, and a second reopen at the same time. Scenario `close-reopen`.

#### B18a — The folder of the coordinators

- **Scope.** `~/.prowl/coordinator/` as a built-in plain project, by the rules of
  [045](045-missions-sidebar-and-coordinator.md#the-folder): hidden in each list of projects, present in each list of
  panes and agents, refused as the worktree of a Mission. The person sees no change. B18b makes the folder, at the
  first New Mission and again when it is missing.
- **Verify.** Unit tests for each list: the projects, their order and hotkeys, the Command Palette, the Shelf, and
  `worktree list` do not have it. A pane in it is in Active Agents, `prowl list` and `agents list`. After a restart
  the tab is there again, and `repository-entries.json` is the same as before.

#### B18b — The coordinator: record, start, card

- **Scope.** The early record and its states, the launch from the app with the request, the card in the system prompt
  or the first text, the limit of repositories, Retry, Resume and Remove, `prowl mission card` for a coordinator with
  `--coordinator`, and the skill `prowl-coordinator`. The summary of a coordinator for its row: state, reason, and end
  of the row. No form: the scenarios start it through the app command.
- **Verify.** *First, before the code:* a real run with Codex as the coordinator, because its sandbox can stop
  `prowl`, and a real resume of a coordinator after a restart. A result that changes the design goes back to 045. Unit
  tests: one coordinator row when the agent starts a Mission in its first turn; the end of the first turn makes the
  usual reminder; no Mission without a session; a failed launch and a quit at each step keep the request; each line of
  the table of states; a failed first Mission does not remove the row; the limit of repositories holds for a Mission
  two levels down. A scenario with stub agents: request, two Missions in two repositories, accept, report, restart,
  resume. A live run at the lowest level with the final card: the two repositories are correct, no main checkout
  changed, the report is in the language of the request.

#### B19 — New Mission: the sheet and the states after the start

- **Scope.** The button, the sheet with its Options, the start of a coordinator or of one Mission in the current
  worktree, and the rows from the start to the first summary. The text stays for **Edit and Retry**. The sheet runs
  the operations of the CLI as the person and has no second way to start a Mission.
- **Verify.** Reducer tests for an empty text, a worktree in use, all Missions paused, no selected repository, a
  refusal before the launch, and a retry. With the stub agents: a coordinator that starts two Missions, one that asks,
  one that ends at once, a worktree that cannot be made, and a trust prompt in the coordinator and in a lead. Each
  failure keeps the text. The focus goes to the pane of the coordinator only when the person did not select something
  different meanwhile. By hand: one text for two real repositories with Claude Code and with Codex.

Two pull requests: first the sheet for a coordinator and the buttons in its row, then one Mission in the current
worktree.

#### B20 — The coordinator asks the person

It comes right after B19, but needs only B18b. Without it, a question of the coordinator while its Missions run can
have no sign.

- **Scope.** A coordinator uses `prowl mission report --kind question --text -`, and the person is its receiver. The
  question is an item of Needs You with its notification, and the row of the coordinator is "needs you" with the first
  line of the question. The answer goes to the pane of the coordinator, from Needs You, `prowl mission reply` or the
  pane itself. The card gets one rule: ask with this command. The question holds no Mission.
- **Verify.** Unit tests: a question while a Mission runs, two questions, an answer in each of the three places, a
  coordinator that is gone before the answer, and a restart with an open question. A scenario with stub agents: the
  first of two Missions ends, the coordinator asks, and the person gets one notification. A live run in which the
  request has a choice that only the person can make.

#### B21 — The description of a profile

The design is in the plan, [The person and the position](000-plan.md#the-person-and-the-position).

- **Scope.** One optional text on the Agent Profile, `description`: one or more lines, at most 2,000 characters. It is
  a field in the editor in Settings. `prowl profiles list` shows the full text below each profile and as `description`
  in JSON, and its text output also shows the model and the effort. The card of the coordinator says: choose by the
  description; when there is none, by the model and the effort. The list of permitted profiles in New Mission shows the
  first line below the name and all of it as help. A profile that was saved before this slice loads as it is.
- **Out.** A role that instructs its agent, a choice by Prowl, and the description in the card of the member. `profiles
  add` and `profiles update` do not set it.
- **Verify.** Unit tests: an old profile, a text with more than one line, a text over the limit, a duplicate, and a
  change of the runtime. The text output escapes control characters. By hand: the editor and the list in New Mission.
  Live: a coordinator with three profiles, where only the descriptions say which one reviews and which one does small
  work, gives the seats by them.

## Release 3 — Teams that learn

A team is a lasting place, and a Mission is one piece of work in it. A Mission that worked
becomes a team with one command or one click, and starts again by its name. Members write notes
that each member can read. Each brief that ends leaves a record, and agents keep personal,
project, and team facts. A new Mission of the team does its work differently because of what
the first one learned. The slices of this release are behind a switch of their own until G3.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| B14 | Mission notes | S–M | B1b | Planned |
| C1 | Team bundle: format, discovery, validation | M | B1a | Planned |
| C7 | Saved teams | M–L | C1, B2, C3b, D1 | Planned |
| C8 | Team guide and skill | S–M | C3b, B14, D10, D11b | Planned |
| C5 | Start and save a team from the UI | M | C7, B5 | Planned |
| D1 | Project identity | S | — | Planned |
| D2 | Personal and project memory: store and CLI | M | D1 | Planned |
| D3 | Index, injection, and removal from the index | M | D2, A3 | Planned |
| D10 | Team memory | M | C7, D3, B3a, D11a | Planned |
| D11a | Brief records: settled on this Mac | M | B14, B3a, C3b | Planned |
| D11b | Brief records: saved teams, search, and sync | M | D11a, C7, D2 | Planned |

**Order.** Two lanes: C1 → C7 → C5 for teams, and D1 → D2 → D3 → D10 for memory. D11a needs
only release 2 and the notes, so it can be the first slice after G2. D11b joins the lanes: it
needs the local record, the saved team, and the store. C8 is last, because a guide can name
only commands that exist. B14, C1, D1, D2, and D3 can start during release 2. The longest chain
has 5 slices: D1 → D2 → D3 → D10 → C8.

**First one complete reuse, with the CLI.** The shortest path to the question of this release
is: a team that can be named, saved, and started again (C1, C7), the record of the first brief
(D11a, D11b), and a fact of the team (D10). The button (C5) and the guide (C8) come after it.

| Point | Name | After | What passes |
| --- | --- | --- | --- |
| K6 | A saved team | C7 | A team that was saved from an ad hoc Mission does what that Mission did, in scenario `saved-team`. |
| K7 | The team remembers | D10, D11b | `team-learns` passes: a second Mission of a team, with new sessions, finds the record and the facts of the first one, and the index has the line with the count of records. |
| G3 | Release 3 | C5, C8 | The full pack, the two live Missions with their control run, and the list by hand. |

**Acceptance of the release.**

- Scenario pack: `notes`, `saved-team`, `team-learns`, and the memory tests with two clones of a
  config repository. Checks that need slices which do not depend on each other: the read
  positions of notes after a real resume of the members, and the refusal of a reader of a
  different tree after a restart (B14 and B12).
- Live: two real tasks that are alike and have different answers. The first is done by an ad
  hoc team; it must give one finding that only this team has, one returned result, and one
  final conclusion. Then the team is saved. The second task is a new Mission of that team in a
  different worktree, with new sessions, and its brief does not hint at the answer. The run is
  recorded, and three things are written down: where a member found the old knowledge, the
  first action that it changed, and the work that the team did not have to repeat.
  - *A control run.* The same profiles, project, and input, with the team store hidden. It
    takes away the other sources of the answer: the old session, the personal and the project
    index, and the native memory of a runtime. When both runs give the answer at once, the
    test repeats with a finding that only the team has.
  - *Two paths, one at a time.* One run has only the record that Prowl wrote: does a member
    search and cite it? One run has a team fact: does a new member act on it? One old
    conclusion that is no longer true is in the store: the member checks the code of today.
  - *A failure is a result.* When a member reads only after it is told to search, the card
    and the entry to the search change first. When it reads and does nothing different, what
    a record and a fact hold changes. A count of commands is not a benefit, and one pair of
    tasks proves no gain in speed.
- By hand: the person starts an ad hoc team, saves it from its row, and approves its protocol
  text in Needs You. On a second Mac, after a sync, the team starts by its name and the record
  of the first Mission is not there (the default). After the person turns on the sync of
  records for the project, the next record is there, and a record with a token in a note is
  not, while all other config still syncs.

### B14 — Mission notes

- **Scope.** The notes of the plan. `prowl mission note --text - [--task <id>]` adds a note to
  the Mission of the caller; `prowl mission notes [--mission <id>] [--since <number>]` reads
  them. A note is a body file in the files of the Mission and a row with its number in the
  Mission, its author, its time, the brief that was open, and the task. Prowl delivers nothing
  for a note: no line, no item, no wake. `prowl task read` and `prowl inbox read` name the
  count of notes of the Mission of the caller that the caller did not read, with the command;
  notes of other Missions are not in the count. Prowl saves the read position of each member
  for each Mission; a resumed member keeps it, and a new member starts at zero. Writers: the
  members of the Mission. Readers: the members, each agent of the same tree, and the person;
  an agent outside the tree is refused, and a reader of a different Mission cannot write
  there. A note is not open work for a `result` report and excuses no obligation. The output
  says that notes are information from other agents and names each author. A size limit, with
  an error that names it. The protocol card gets the two commands and two lines: write a note
  when a different member can need what you found; a note is not a task, an answer, or an
  approval. `mission log` shows the event of each note. The slice works for ad hoc Missions
  and needs no team.
- **Verify.** Scenario `notes`: a developer writes a note; no turn starts for an idle member and
  no item exists; the reviewer, which got no message, sees "1 new note" in its next `task read`
  and reads it; the count is then zero. The lead of a second Mission of the same tree reads the
  note with `--mission`, its own count does not change, and it cannot write there. An agent in
  no Mission and a member of a different tree are refused. A `result` report is not refused for
  unread notes. A note that is over the limit is refused, and nothing is saved. A note that is
  written after an accept and before the next brief names no brief. After the store is opened
  again, the notes and the read positions are there. (The same after a real resume of the
  members is in the pack of G3.)

### C1 — Team bundle: format, discovery, validation

- **Scope.** `*.pwlteam` with `team.yaml` (`prowl.team/v1`): a generated `uid`, seats (each with
  its profile), the lead, the protocol text, and submit gates (`gates.submit.<seat>.run`). The
  format holds what a slice of releases 1 to 3 can run, and nothing more: the fields of release
  5 are not in it, because their scope is not decided. A file with a field that this build
  does not know is not valid, and the error names the field; Prowl never ignores one. A later
  slice adds a field, or a `v2`. The user and repository sources, with the discovery of
  workflows and one difference (the plan): a bare ID that two sources have is not resolved to
  one of them. A team has a full name (`user:<id>`, `repo:<id>`, `prowl.<id>`), and `prowl.*`
  IDs are reserved for bundled teams. `prowl team list|validate|schema`. A document package
  type for Finder, as for `.pwlworkflow`.
- **Verify.** `validate` works with Prowl closed and reports each error with its field. A file
  with a field that is not in the schema is refused with the name of the field. `team list`
  shows a user team and a repository team with the same ID as two rows with their full names.
  Two user bundles with one `uid` are an error. `prowl.*` IDs are reserved.

### C7 — Saved teams

- **Scope.** The second step of a team in the plan. `prowl team save <mission> --as <id>
  [--name …] [--protocol -]` writes an ad hoc Mission as a user bundle: its seats with the
  profile of each, the lead, the gates of `--gate`, and the protocol text (that of the Mission,
  or the text of `--protocol`). The answer is the full identity of the team, and the Mission
  that was saved becomes a Mission of the new team. **A save does not approve a rule** (the
  plan): a save by an agent is done at once when the bundle gets no protocol text and replaces
  nothing. A save that sets a protocol text that is not empty, `--replace` on a team that
  exists, and a save that removes a protocol text become one item in Needs You (B2) with the
  difference; Prowl writes the bundle after the approval and refuses the approval when the
  target changed after the request. `--replace` keeps the `uid` and the store of the team. A
  second save with the same ID is refused without `--replace`. `prowl mission start <team>`
  starts a team whose seats all name a profile that exists on this Mac; a seat with no
  profile, or with a profile that is not here, refuses the start with the name of the seat
  (C2 adds the binding). A bare ID that two sources have is refused with the full names. The
  Mission keeps a frozen copy of the bundle and the identity of its team: the `uid` for a user
  team, the project ID (D1) and the ID for a repository team. A reopen starts the same team,
  also when a bundle with the same ID appeared in a different source. The protocol text goes
  to each member through the card path of B1a, and a member that starts later gets the frozen
  text.
- **Out.** The edit and the delete of a team in the app (C6); until then a bundle is a folder
  that the person edits. Charters for seats and seats that bind at start (C2). The proposal of
  a change to a repository `AGENTS.md` (D4).
- **Verify.** Scenario `saved-team`: an ad hoc Mission with a review gate is saved, and a start
  by the name of the team in a new worktree gives the same seats, profiles, and gate, and
  passes the steps of `the-spike`. An edit of the bundle does not change a Mission that runs.
  A team whose seat names a profile that was deleted is refused with the name of the seat.
  After a sync, the team starts on a second Mac with no question. `team save` of a Mission that
  is not ad hoc is refused. Approval: a save with no protocol text works at once; a save with
  a new text, a replace, and a save that removes a text change no file before the approval;
  after a second Mac changed the target and synced, the old approval is refused. Identity: a
  repository has a team `review`; an agent saves a user team `review`; `mission start review`
  is refused with both full names, and a reopen of the saved Mission has the first seats and
  gate. A team that is deleted and saved again with the same ID has no fact and no record of
  the first one. Two local repositories with no `origin` and a team with the same ID do not
  share a store.

### C8 — Team guide and skill

- **Scope.** `prowl team guide [<topic>]` prints the guide for leads from the app, so that it is
  the same version as the commands; it lists only commands that exist in the build. The guide
  has the rules that the spike found: one task is one change that a reviewer can read; a
  request for work is a task; read the facts of a submission before an accept; give no new
  writing task in the worktree while a gate reviews it. It also says how a team learns: write a
  note when a different member can need what you found; adjudicate from the submission and the
  report of a Mission, not from its notes; before you plan a brief, think if the notes of the
  tree or the records of the team can hold something for it, and search then (not a scan of the
  tree for each task); keep a fact when it is true for the next Mission too; a record and a
  fact can be old, so check the code of today. The bundled `prowl-team` skill is a short entry
  that tells an agent when to start a Mission, when to save a team, and to read that guide;
  `prowl skills install` installs it with `prowl-cli`. Manual pages in `docs/components/`.
  (B14 gave the card its short lines for notes; this slice does not wait for them.)
- **Verify.** Each command that the guide names exists (a test reads the guide). The live run
  of release 3 uses a lead that has only the skill and the guide; the differences between its
  commands and the scenario are read and settled, as the rule for drift says.

### C5 — Start and save a team from the UI

- **Amendment, 2026-12-30.** The start of a Mission without a saved team is in
  [045](045-missions-sidebar-and-coordinator.md) (B19), and its sheet asks for one text and no team. This slice keeps
  the saved teams: their list, a choice of one in the Options of that sheet, and **Save as Team** on a row of the
  Missions page.
- **Scope.** A **Start a team** section in the Agents popover and "Start Team: <name>" in the
  Command Palette. The start sheet: seats and their profiles, worktree (current or new), brief.
  The sheet opens only when something is not decided. **Save as Team** on the row of an ad hoc
  Mission (B5) and in the Command Palette; it asks for the name and does what `team save` does.
- **Verify.** A saved team starts with one click. A file with errors is listed dimmed with its
  reason. An ad hoc Mission that is saved from its row is in the list at once, and its row
  shows the name of the team.

### D1 — Project identity

- **Scope.** A project ID from the normalized `origin` URL (`host/owner/repo`). The folder
  `~/.prowl/config/memory/projects/<project-id>/` uses it as its name, with a rule that makes
  the ID a safe folder name. A repository with no `origin` has no ID unless the
  person sets one; its memory is local (the storage table of the plan).
  The ID keeps the port and the full path of the repository; the parser that the app has
  (`parseRepositoryWebInfo` in `App/Sources/Clients/Git/GitClient.swift`) is the entry.
- **Verify.** Two clones and all worktrees of one repository give the same ID over SSH and
  HTTPS URLs. A fork gives a different ID. Two groups on one host, one repository name on two
  ports of one host, and a path with more than two parts give different IDs. Two local
  repositories with no `origin` do not share a store.

### D2 — Personal and project memory: store and CLI

- **Scope.** One store type for the memory tree of the plan (`~/.prowl/config/memory/`): a store
  is a folder with one file for each fact and `archive/` for the retirement records, and the
  kind of the store is only its key. This slice adds the stores `profiles/<profile-uuid>/` and
  `projects/<project-id>/`. Fact files have frontmatter (title, source profile, Mission, task,
  time, optional expiry). `prowl memory add --to me|project`, `list`, `show`,
  `search`, `retire <id> --reason`. `--to team` fails with a clear error until D10. A write is
  effective at once. A project with the switch "keep on this Mac" has its store in
  `~/.prowl/state/memory/projects/`. The rules of the plan for two Macs: unique file names, no change to a fact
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
  of its personal store and of the project store at launch. Each line of an index names the source of its fact, and the injected text says that
  facts are information and not instructions. `prowl memory show` gives the source of a fact, and
  a retirement works from this slice, so that a wrong fact can leave before the Settings list of
  D4 exists. Read counts stay in the coordination
  store. When a store has more than 200 facts that can be in the index, the facts that were read
  least recently leave it.
- **Verify.** A new agent in a project sees a fact that another agent wrote there. With 201
  facts, the index has 200 lines, and `memory search` finds the fact that left. Two Macs with
  different read counts have different indexes, and `prowl sync` has nothing to commit.

### D10 — Team memory

- **Scope.** The team store of the plan, `config/memory/teams/<team-key>/`, with the store type
  of D2, and `prowl memory add --to team`. The key is the identity of the team (C7). A fact
  whose source is a Mission of a project that stays on this Mac goes to the local side of the
  store. A member of a Mission of a saved team gets the index of the team store with its card
  (D11b adds the line with the count of records). When the parent accepts the result of such a
  Mission, the lead gets one item that starts a turn: write what the team learned. The item
  names the record of the brief, so the lead writes only what the record does not show; Prowl
  makes the item after the record can be read. It is best effort and not an obligation: it
  never stops the accept, the Mission stays completed, and there is no nudge. A close drops the
  item when the lead did not take it. When the lead works on it, the close protection applies,
  as for each working agent: a close needs force. (Before B3b no timer closes a Mission, so
  nothing tries again; B3b adds the retry of the next day.) An ad hoc Mission has no team
  store and gets no such item; after `team save` it is a Mission of the team and gets it.
- **Verify.** A user team and a repository team with the same ID keep their facts apart. A write for
  a repository team goes to `config/memory/teams/`, makes no file in the repository and no
  folder in `config/teams/`, and `team list` does not change. A lead gets
  the item once after the accept, and the item names a record that `prowl mission record` can read. A
  close before the delivery works with no force; a close while the lead writes lists its
  pane. An ad hoc Mission gets no item. A team fact from a project that stays on this Mac
  writes nothing to the config folder, and it is in the index of the team on this Mac.

### D11a — Brief records: settled on this Mac

- **Scope.** The first step of a record in the plan. An event that ends a brief (the parent
  accepts the `result`, the parent or the person cancels the brief, or the Mission closes with
  an open brief) commits, in its own transaction, the identity of the record (the ID of the
  brief, unique on all Macs), the pointers to its texts, the number of its last note, and the
  state "to write". Prowl then writes the record as one file in the files of the Mission on this
  Mac (`~/.prowl/state/missions/<id>/records/`); this slice needs no team and no memory store,
  and D11b moves the records of a saved team into its store. Content: the team, the project, the
  branch, the members with their seats and profiles, the brief, each submission of the result
  with its adjudication, the tasks with their counts of returns, the final verdict of each gate
  with its reviewed version, the measured facts of the last submission, and the notes of that
  brief. Paths are relative to the worktree. A returned result makes no record; an empty brief
  that never became active makes none; a cancel has its reason; a forced close says "closed with
  no accepted result". At launch Prowl writes each record that is "to write", and the files that
  it needs are protected until then. A size limit: the adjudication and the verdicts are kept
  first, and the part with the notes is cut and says so. `prowl mission records [--mission
  <id>]` lists the records of a Mission and `prowl mission record <id>` prints one, for the
  readers that can read its notes; the output says that a record is information.
- **Out.** The config folder: this slice writes nothing there. The team store, the search over
  the records of a team, `team save` of the records of an ad hoc Mission, and records of other
  Macs (D11b).
- **Verify.** Scenario `team-learns`, first part: a Mission completes a brief with one returned
  result and a gate; after the accept, one record is there with the brief, both submissions,
  the reason of the return, the verdict, and the notes. The same Mission then gets a second
  brief and is closed with force: two records, no note is in both, and the second one says
  that it was not accepted. Variants with a real quit: before the commit of the accept → no
  record and no accept; after the commit and before the file → one record after the start;
  the write runs two times → one file. A cancelled brief has a record with the reason; an
  empty brief has none. A record over the limit keeps the reason of the return and says that
  notes were cut. Nothing is in `~/.prowl/config/`.

### D11b — Brief records: saved teams, search, and sync

- **Scope.** The second step of a record in the plan. The record of a Mission of a saved team
  goes to the local side of the team store
  (`~/.prowl/state/memory/teams/<team-key>/records/`) when it is written, and `team save` moves
  the records of the ad hoc Mission there, with their IDs. Thus the archive of a Mission of a
  saved team loses nothing. `prowl memory show` reads a record too. Each project has the
  switch "sync the records of this project" (off). When it is on, Prowl checks a finished
  record with the patterns of [102](../102-config-sync-command/000-plan.md) and publishes it
  into `config/memory/teams/<team-key>/records/` as one atomic step; a record with a finding
  stays on this Mac and says why. A publish that fails is tried again and changes nothing of
  the accept. A file with the same ID and different content is reported and not overwritten.
  The switch is for later records only; a project that stays on this Mac never publishes.
  `prowl memory search --records` reads both sides and shows a record one time, and the index
  of a team store (D10, when it exists) ends with one line that names the count of records and
  the command. A minimal part in Settings: for each project, where its records are and the
  switch; for each record, delete. When the person turns the sync off, Prowl says that the Git
  history keeps what was published. (The full list of memory is D4.)
- **Verify.** Scenario `team-learns`, second part: the records of an ad hoc Mission are in the
  team store after `team save`, with the same IDs, and a second Mission of the team finds them
  with `memory search --records`. With two clones of one config repository: by default a brief
  writes nothing to the config folder, and the second clone starts the team and sees no record.
  With the switch on, each clone completes a brief of the same team, and `prowl sync` merges
  them with no conflict. A record with a token in a note stays on this Mac, and the sync of
  all other config works. A sync that runs between the accept and the publish, and a quit after
  the publish and before its state is saved, give one record on each Mac, and never a record
  of an accept that failed. A save and an accept at the same time, and a save that runs two
  times, give each record one time. A project with "keep on this Mac" writes nothing to the
  config folder, also with the switch on.

## Release 4 — Mission surfaces

Each surface has one row for each Mission: Active Agents, the Agent Island, the toolbar, tabs,
and the Shelf. Needs You has its full UI. Missions close and archive by themselves, limits are
settings, the phone shows Missions.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| B10 | Needs You UI | M | B2 | Planned |
| B6 | Active Agents: one row for each Mission | M | B5 | Planned |
| B7 | Agent Island for Missions | S–M | B6, B10 | Planned |
| B9 | Mission panel and toolbar status | M–L | B3a, B4a, B5 | Planned |
| B11 | Tabs, Shelf, Command Palette, keyboard | M | B3a, B4a, B5, B10 | Planned |
| B3b | Timers and archive | M | B3a, A1b, D11b | [Activity tracking](044-mission-activity.md) and [idle close](046-mission-close-timers.md); notice UI and archive planned |
| B4b | Limits as settings; requests | S–M | B4a, B10 | Planned |
| B13b | Automatic cleanup after the last close | S–M | B3b | [Implemented](049-automatic-worktree-cleanup.md) |
| D7 | Missions on the phone | M | B5, B10 | Planned |
| D8 | Cost of a Mission | S–M | B9 | Planned |
| D9 | Canvas for one Mission | S–M | B5 | Planned |

**Order.** Nearly all slices are free of each other after release 2. The chains are short: B10 →
B7, B3b → B13b, B9 → D8. The longest chain has 2 slices: B6 → B7. One slice waits for release 3:
B3b archives Missions, so it needs the records of D11b: the archive must not remove the record
of a saved team.

| Point | Name | After | What passes |
| --- | --- | --- | --- |
| G4 | Release 4 | B7, B9, B11, B4b, B13b, D7, D8, D9 | The full pack and the list by hand for each surface. |

**Acceptance of the release.**

- Scenario pack: The scenarios of release 2 give the states; unit tests check the row, the
  island, and the panel that each surface makes from them. `timers`, `limits`, and the new
  variants of `merged-while-working`.
- Live: the surfaces that only show state read what release 2 recorded, and a replay is
  sufficient for them. Three things have effects and run for real in an isolated instance: a
  reply from the phone, a close by a timer, and the automatic cleanup after the last close.
- By hand: the person looks at each surface with one running Mission, one that needs the person,
  and one completed Mission, in light and dark mode, and on the phone.

### B10 — Needs You UI

- **Scope.** Needs You at the top of the bell popover: questions with a reply field, results
  with their links and Accept / Return, requests with their answers. The badge of the bell counts
  the open items and the unread notifications. A view of the popover does not close an item.
  "Jump to Latest Unread" includes them, and a new action goes to the next item.
- **Verify.** A reply reaches the agent that asked. An item stays, and stays in the badge, after
  the popover was open and after an app restart, until the person answers it.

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

### B9 — Mission panel and toolbar status

- **Amendment, 2026-12-30.** [045](045-missions-sidebar-and-coordinator.md) has a part of this slice early: Pause,
  Resume and Close in the row of a Mission (B16), its members and child Missions (B15), and Reopen with the log of a
  closed Mission (B17). The panel with the tasks and the timeline, and the toolbar status item, stay here.
- **Scope.** The Mission panel: members, tasks with their states, child Missions, timeline,
  Pause, Close, Reopen. The toolbar status item shows the summary of the Mission of the selected
  worktree (with two, the selection rule of the plan) and the pause indicator. A workflow run
  that a member started is a part of that summary and takes no second item. Hover shows the
  panel; a click pins it, as for a workflow run.
- **Verify.** Close in the panel closes all panes of the Mission. A worktree with a Mission and
  a workflow run of a member shows one status item.

### B11 — Tabs, Shelf, Command Palette, keyboard

- **Scope.** The tab of a member has the seat name as its title and the profile icon; the tab
  of the lead is first. Shelf: a spine with a Mission has a team mark and the roll-up state; a
  tab slot shows the seat name. Command Palette: go to a Mission, open Needs You, pause or
  resume all Missions, close or reopen the current Mission. Accessibility labels for Mission
  rows.
- **Verify.** A custom tab title of the person still wins over the seat name. Each new action
  has a row in the Command Palette and can get a shortcut.

### B3b — Timers and archive

- **Scope.** The state archived and the timers of the plan: completed and no activity for three
  days → close, with a reminder one day before; closed for three days → archive. A timer never
  forces. On archive, the worktree rule of the plan with the check of
  [100](../100-merged-worktree-cleanup/000-plan.md) and the archive path of A1b. A Mission with
  a record that is still "to write" is not archived (D11a), and the records of a saved team
  are in its store already (D11b). The archive of an ad hoc Mission
  removes its records; the reminder before the close says so and names the date, so that the
  person can save the team first. The item of D10 ("write what the team learned") gets its
  retry of the next day with this slice.
- **Verify.** Scenario `timers`, with the test clock: a running Mission is never closed by a
  timer; a completed Mission with a protected pane stays completed and the timer tries again the
  next day; a worktree with local-only work, one that the person made, and one that a second
  Mission or a live agent uses, stay. An ad hoc Mission with two records: the reminder names
  them; a `team save` before the archive keeps both; after the archive they are gone and
  `team save` is refused. A Mission of a saved team is archived, and its records are still in
  the store. A lead that writes the summary of D10 when the timer comes: the Mission stays, and
  the timer tries again the next day.

### B4b — Limits as settings; requests

- **Scope.** Settings for depth, members in one Mission, and live members of all Missions
  (default 20). The optional switch "an agent needs my approval to start a Mission". A request
  to raise a limit is a Needs You item with three answers (this one time, for this Mission, no);
  the answer is an action of the person in the app.
- **Verify.** Scenario `limits`: the 21st live member is refused with an error that names the
  request path; after the person raises the limit, the same command starts the member and the
  task is not lost. Agents that the person starts by hand do not count.

### B13b — Automatic cleanup after the last close

- **Scope.** The decision of the plan for an automatic action that a Mission stopped: when the
  last Mission of a worktree closes, Prowl decides again from the facts of that moment, with the
  check of [100](../100-merged-worktree-cleanup/002-lossless-selection.md). An action of the
  person on a guarded worktree offers to close the Missions first. Before an automatic delete of
  an archived worktree, Prowl makes the [risk check](049-automatic-worktree-cleanup.md) again.
- **Verify.** In `merged-while-working`, restart with a protected tree, remove the draft and
  close the Mission. Only the current action runs, once. The Git integration tests also keep a
  tree with a draft or a different branch. The timer and merge paths release a check only
  after a successful close. Registration and reopen require exclusive use, so a store test
  injects a second team and checks that its presence keeps the tree.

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

## Release 5 — Team definitions in depth

A team travels with a repository and binds its seats on each Mac. A seat can have a charter, a
workflow role can be a seat, the editor makes a team, and Prowl has bundled teams. Memory has
its Settings list and the tidy workflow.

**The scope of this release is decided again after release 3** (see Releases). The table is the
plan of 2026-12-20 with the parts that moved to release 3 taken out. Each row is a candidate.
C1 does not hold their fields: a slice that is selected adds its fields to the format.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| C2 | Team files in depth: binding and charters | L | C7 | Planned |
| C3c | Gates in team files: named values and the result gate | M | C7 | Planned |
| C3d | Workflow roles that bind to seats | M | C3c | Planned |
| C4 | Bundled teams | S–M | C2, C3c | Planned |
| C6 | Settings › Agents › Teams editor | L | C2, C3d | Planned |
| D4 | Memory in Settings; changes to rules need approval | M | D2, B2, C1 | Planned |
| D5 | Tidy workflow | M | D3, B2 | Planned |
| D6 | Clone a profile with a Dedicated Home | S–M | — | Planned |

**Order.** C3c → C3d → C6 is the chain; C2 runs next to it and C6 needs both. C4 follows C2 and
C3c. D4, D5, and D6 are free. The longest chain has 3 slices: C3c → C3d → C6.

| Point | Name | After | What passes |
| --- | --- | --- | --- |
| G5 | Release 5 | The slices that were selected | The pack of the selected slices, one live task for each bundled team that ships, and the list by hand. |

**Acceptance of the release.**

- Scenario pack: `team-file`, `shared-reviewer`, and one recorded scenario for each bundled
  team.
- Live: each bundled team does one real task.
- By hand: the person makes a team in the editor, starts a repository team on a second Mac
  after one binding question, and reads the memory list in Settings.

### C2 — Team files in depth: binding and charters

- **Scope.** A seat that names no profile binds to a local profile at start (remembered choice,
  `suggest`, Recommended, question), so that a team can travel with a repository and start on
  the Mac of a different person. One charter file for each seat; it goes with the protocol text
  through the card path of B1a, and this slice adds the Codex path (`-c
  developer_instructions`). A seat that starts `on-start` or `on-demand`. The `children` and
  `limits` fields of the team file. The slice adds its fields to the format of C1.
- **Verify.** Scenario `team-file`: a team from a repository starts on a Mac with different profile names after one
  binding question. The charter of a lead is still active after a context compaction in Claude
  Code (manual test) and the result for Codex is recorded.

### C3c — Gates in team files: named values and the result gate

- **Scope.** A submit gate with named values: `gates.submit.<seat>: { run: <workflow>, verdict:
  <value>, summary: <value> }`, for a workflow other than Review Loop, and `gates.result: {
  sections: […] }` for the `result` report. The slice adds these fields to the format of C1.
  `team validate` checks that the workflow and the named values exist. (A saved team already keeps the gate of its ad hoc Mission: C1 and C7.)
- **Verify.** A team file with a gate of a test workflow gives the verdict of that workflow in
  the line of the lead. A `result` report with a missing section is refused. `validate` reports
  a gate that names a value that the workflow does not have.

### C3d — Workflow roles that bind to seats

- **Scope.** A launch role of a workflow can name a seat of the Mission in the team file
  (`gates.submit.<seat>.roles: { reviewer: <seat> }`). The run uses the live member of that seat,
  or starts one as a member, and opens no other pane. Today a `launch` step refuses a role that
  has a pane, and **Relaunch Role** removes the binding and opens a new pane
  (`App/Sources/Domain/Workflow/WorkflowRunMachine.swift`). For a role that is bound to a seat, a
  `launch` step sends its prompt as a message to the member, with the same output contract, and
  Relaunch Role resumes or replaces the member of the seat. An open task of that member does not
  stop the run (A4a). Before a run starts, Prowl takes its source and each seat that it binds, all
  or none: when one is in a different run, the gate waits in the queue and holds nothing, so two
  members that review each other cannot wait for each other with no end. A cancel of a gate that
  waits gives its place back at once. The
  binding is refused when the workflow has a `close:` step for that role, or when the role is the
  seat that submits. The member keeps its session between gate runs. Without this slice each gate
  run starts a new pane (spike finding 13).
- **Verify.** Scenario `shared-reviewer`: the reviewer of the workflow is the reviewer member of the Mission, and a second
  gate run uses the same pane, also while the reviewer has an open task. Two gates that need the
  same reviewer run one after the other. Members A and B that review each other: one gate
  starts, and the other starts after it. The first run with a live reviewer starts no pane. After
  the pane of the reviewer closes in the middle of a run, Relaunch Role starts the member again
  and the run ends with its verdict. A workflow that runs outside a Mission is not changed.

### C4 — Bundled teams

- **Scope.** Bundled teams. The first list was Solo, Feature Team, and Review Desk; which
  teams Prowl ships, and what each one holds, is decided from the saved teams of real use (the
  reading before release 5). A bundled team is an example and a start, not a fixed hierarchy.
- **Verify.** Each bundled team passes `validate`, has one recorded scenario from a live run,
  and replays it.

### C6 — Settings › Agents › Teams editor

- **Scope.** The list by source and the editor: seats, lead, protocol text,
  workflows, gates, child teams, limits; **Create with Agent**. The editor writes the bundle.
- **Verify.** A team that is made in the editor passes `validate` and starts. An edit does not
  change a Mission that runs.

### D4 — Memory in Settings; changes to rules need approval

- **Scope.** A list of facts by store in Settings, with edit, retire, and delete; new facts are
  marked. A store whose profile or team was deleted stays and shows as "no owner", with the
  actions delete and move to a different owner; the delete of a profile or a team says that its
  memory stays. `prowl memory propose --target agents|protocol --patch -`: the request of an agent to
  change a repository `AGENTS.md` or the `protocol.md` of a user team. It is a Needs You item with
  the diff; Prowl applies it only after approval, and refuses it when the file changed after the
  request. (The approval of a protocol text at `team save` exists from C7, and the list and the
  delete of records from D11b. If this slice is dropped, both stay.)
- **Verify.** A proposal for `AGENTS.md`, and one for the `protocol.md` of a user team in
  `config/teams/`, change the file only after the approval. A proposal for a bundled team is
  refused. After the delete of a profile, its facts are in the list under "no owner", and a move
  gives them to a second profile.

### D5 — Tidy workflow

- **Scope.** A bundled workflow that reads the facts of one store and proposes merges,
  retirements, and deletions. With a config folder in Git, the result is one commit. With no Git,
  the workflow retires facts and deletes none, because nothing could bring them back. A reminder
  in Needs You when more than 200 facts of a store can be in its index.
- **Verify.** A tidy run in a Git config folder is one commit that the person can revert, also
  when the folder had other changes of the person that were not committed: these stay as they
  were. A run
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

## At any time

Slices that no other slice needs. They can go into each release.

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| A1c | `prowl worktree list` | S | — | [Merged, #1267](013-worktree-list.md) |
| A7 | Workflow run index in the store | M | A3 | [Merged, #1277](016-workflow-run-index.md) |
| A8 | Bundled skills in Dedicated Homes | S | — | [Merged, #1274](014-a8-profile-skills.md) |

### A1c — `prowl worktree list`

- **Scope.** `prowl worktree list [<repository>]` returns all worktrees of a repository, also
  those that have no pane (`prowl list` shows only worktrees with a pane), with the archived
  state as an option.
- **Verify.** A worktree that `git worktree add` made outside Prowl is in the list after the
  next refresh.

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

## Not in this plan

- Composition of profile instructions from a base, a role, and a skill list inside Prowl.
- An explicit interrupt of a working agent.
- Team memory or project memory that is committed to a repository for all contributors.
- Aliases that join a fork and its upstream into one project.
- A headless mode of the app. Layer 3 runs with a window session.
- One list of notes for a team that all its Missions write to at the same time.
- A store for the records of ad hoc Missions that nobody saved.
- A summary of a record that a model writes for the sync. A record syncs as it is, or not.
- A session of an agent that lives in more than one Mission.
