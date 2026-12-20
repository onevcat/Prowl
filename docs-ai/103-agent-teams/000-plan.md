# 103 — Agent Teams and Missions: Plan

| | |
| --- | --- |
| **Status** | Planned |
| **Anchor date** | 2026-12-20 |
| **Primary PRs** | #1251 (this plan); slices in [slices.md](slices.md) |
| **Related** | [053-agent-profiles](../053-agent-profiles/000-plan.md), [063-agent-workflows](../063-agent-workflows/000-plan.md), [064-agent-completion-signals](../064-agent-completion-signals/000-plan.md), [090-agent-composer-adapters](../090-agent-composer-adapters/000-plan.md), [100-merged-worktree-cleanup](../100-merged-worktree-cleanup/000-plan.md), [101-portable-config-directory](../101-portable-config-directory/000-plan.md), [102-config-sync-command](../102-config-sync-command/000-plan.md), `docs/components/cli.md`, `docs/components/workflows.md` |

This entry has four more files:

- [slices.md](slices.md) — living delivery plan: the test scaffold, four releases, and each PR
  slice with its ID, scope, dependencies, and verification.
- [slices.html](slices.html) — the slices, their dependencies, the checkpoints, and the release
  gates as one diagram (Chinese).
- [002-protocol-spike.md](002-protocol-spike.md) — the protocol test that ran before this plan
  and what it changed.
- [proposal.html](proposal.html) — the discussion paper (Chinese) with the user stories, the
  sequence diagrams, and the UI mock-ups. It is a reference. When it and this plan disagree,
  this plan is correct.

## Background

Prowl runs many agents side by side, and one agent can start and prompt another through the
`prowl` CLI. Three limits stop an agent from driving parallel work in several worktrees:

- **The dispatcher must block.** A result reaches the dispatcher only through
  `prowl agents wait --dispatch`. While it waits, its turn does not end, and the person cannot
  speak to it.
- **The state is not durable.** Dispatch records are in memory
  (`App/Sources/Features/Terminal/BusinessLogic/AgentDispatchStore.swift`, 256 records). A
  workflow run is marked interrupted at launch. A pane gets a new UUID after a restart, and its
  Agent Profile identity is lost. Prowl updates often, and each update is a restart.
- **There is no structure above a pane.** No command makes a worktree. Nothing records which
  agents work together, who leads, and who reports to whom. The sidebar shows one activity
  mark for each worktree, not the agents in it.

The discussion of 2026-12-12 and 2026-12-20 set the direction: the person speaks to one agent;
that agent starts teams in worktrees; each team has one lead and one exit for its reports; the
tree of teams grows downward. This must be a prepared orchestration, not free agent-to-agent
chat.

## Goals

- **Agent Team**: a definition of seats, their instructions, gates, and limits. It is a bundle
  that syncs with the config folder or travels with a repository. An agent can also make a
  team ad hoc from Agent Profiles, with no file.
- **Mission**: one team at work in one worktree, with one parent. Missions make a tree with
  the person at the root. From the outside a Mission is the same as one agent: a task goes in,
  and reports come out through one seat.
- **No polling and no blocking.** Prowl delivers each item at once and records its state. An
  agent ends its turn and Prowl wakes it.
- **Adjudication is structure, not prompt text.** A submitted task must be accepted or
  returned. Fixed steps are gates that Prowl runs. Only the judgement stays with the lead.
- **Durable.** Missions, members, tasks, and items survive an app restart, and members can be
  resumed with their native sessions.
- **Visible.** The sidebar shows the agents and Missions in each worktree. One durable list
  holds the items that need the person.
- **Portable people.** Profiles, teams, and three kinds of memory sync between Macs.
- **Building blocks.** Each layer is useful without the layer above it: primitives, then ad
  hoc Missions, then team definitions.
- **Accepted by tests.** The work is large, and the person does not read each line. A scaffold
  with scripted stub agents and recorded scenarios accepts each slice with no real model; a real
  run is needed one time for each release. The scaffold is infrastructure of the project and
  serves later features too.

### Non-goals

- A second step language. Fixed procedures stay workflows; a gate starts a workflow.
- Free messages across Missions. Only the parent and the lead speak across the boundary.
- A kanban board as the primary surface.
- An agent that answers the permission prompt of another agent (first version: the person only).
- A fixed role hierarchy in the product. Bundled teams are examples.
- Integration with the team features of one runtime (for example Claude Code agent teams).
- A change to the memory of a runtime. Native memory stays in use next to Prowl memory.
- Sync of coordination state. It is local to one Mac.

## Design / Approach

### Terms

| Term | Meaning |
| --- | --- |
| Agent Profile | The person: runtime, model, home, instructions, skills, memory. Exists; memory is new. |
| Agent Team | A definition: seats, charters, protocol text, gates, limits. Bundle `*.pwlteam`, or ad hoc. |
| Seat | A position in a team: duties, and who it reports to. |
| Mission | One team at work in one worktree, with one parent. |
| Member | An agent that holds a seat in a Mission. It has a durable name and a saved native session. |
| Task | Work that one party gives to another. It is submitted, then accepted or returned. Extends `dispatch`. |
| Message | Text between members of one Mission. No receipt. With `--ask` it is a question and expects a reply. |
| Notice | An event that Prowl writes to the inbox of a member. |
| Report | A message from the lead to the parent: `progress`, `question`, or `result`. |
| Gate | A fixed step that a team file declares and Prowl runs. |
| Submission | One attempt to complete a task. A returned task keeps its ID; its next submission gets the next number. |
| Waiting | The state of an agent that ended its turn because another party must act first (see Obligations). |
| Needs You | The durable list of items that need the person. |

### Structure rules

1. A Mission has one home worktree. Parallel writing uses child Missions in other worktrees. A
   worktree has one live Mission with a team: `mission start` and `reopen` refuse a second one.
   Only the person can force it, and the confirmation lists the Missions that are there. A
   coordinator does not count. Prowl does not promise that files are safe from a second writer:
   a team file cannot stop a process in a terminal.
2. A Mission has one parent: the person, or a member of another Mission. An agent that is not
   in a Mission becomes a Mission with one seat (a *coordinator*) when it starts its first
   Mission. A coordinator is a node of the tree and nothing more: it uses one level of the
   depth, but it does not count as a live member, its pane is not closed to other agents, and
   it can speak to agents that are in no Mission, as today. A coordinator is durable: Prowl
   saves its identity and its native session when it starts its first Mission, and refuses the
   start when it cannot (the error says how to correct this). Thus an app restart does not cut
   the root from its tree.
3. Only two parties speak across the boundary of a Mission: the parent and the lead. Tasks and
   replies go down. Reports go up, and only the lead sends them. A team file cannot name a
   different spokesperson.
4. To the parent, "give a task to a member" and "start a Mission with a brief" are the same
   operation. Both end with a submission that the parent accepts or returns.
5. The tree has a depth limit. The default is three levels of Missions.
6. The person can type in each pane, as today. Prowl makes no item for that text, and the
   reminder rules of today apply to that turn.
7. The person can do each action of a parent in each Mission: reply, accept, return, resume,
   close. Thus a Mission whose parent is gone is never without an owner. The person can also
   make an agent pane the parent of a Mission whose parent is gone ("adopt").
8. A Mission has at most one open brief from its parent at a time; its members can hold many
   tasks. A Mission that the person starts by hand, with no brief, gets an empty brief ("from a
   manual session"). An empty brief is inactive: Prowl delivers nothing for it and sends no
   nudge, and the Mission can close. It becomes active at the first assignment or at the
   `result` report. Thus the lead always has something to submit, and the person always has
   something to accept. A returned result keeps the brief; work after an accept is a new brief.

### Channels and delivery

| | Task | Message | Notice | Report |
| --- | --- | --- | --- | --- |
| From → to | Lead → member; parent → lead of a child Mission | Member → member, same Mission | Prowl → a member, or the parent | Lead → parent |
| Receipt | Yes, and it must be adjudicated | No | No | A `result` report is the submission of the Mission |

One delivery rule applies to all four (decision of 2026-12-20):

| Target state | Prowl action |
| --- | --- |
| Idle | Deliver at once. A turn starts. |
| Working | Deliver at once. The runtime decides how it takes the text. |
| Blocked on a prompt | Hold in the queue. Deliver after the prompt is gone. |
| A person types in the pane | Hold in the queue. The draft rules of today apply. |

There is no other reason to hold. A member that is in a gate workflow gets its items as each
other member does (spike finding 6). **Pause** stops the delivery of a full Mission; it is a
control of the person or the wake breaker, not a delivery rule. The Mission summary shows when
items wait for a draft or a prompt, because a forgotten draft can hold a queue for a long time.

- Prowl types one line: a headline and the command that reads the body. The agent pulls the body.
  The delivery uses `App/Sources/CLIService/AgentPromptDelivery.swift` and the readiness rule of
  `agents.input` ([089.008](../089-mirror-ios-redesign/008-s6-input-while-working.md)).
- **Trust.** The typed line is a pointer, not an authority. Prowl identifies the sender of
  each item when the item is made, with the caller resolution of today
  (`App/Sources/CLIService/CLICommandContext.swift`: the process ancestry, and the thread map
  for the shared Codex daemon). Each line carries the ID of its item, and an agent acts only on
  what `prowl inbox read` or `prowl task read` returns for that ID. A line that some other
  process typed has no item behind it. A token in the line adds nothing: an agent can check a
  token only if it asks Prowl, and the item ID is that check. (The lines of a workflow step keep
  their step token.)
- **Who can speak to whom.** One policy, in one place of the app, applies when the sender *or*
  the target is a member. It covers each path: `prowl send`, `prowl key`, `prowl agents
  dispatch`, the socket command `agents.input`, messages, tasks, reports, and a workflow that
  names a pane as a role. `prowl read` and `prowl agents read` stay open for diagnosis. A shell
  pane with no agent is not in the policy.

  | Sender → target | Result |
  | --- | --- |
  | The person → a member. The person is: keys in the pane, the authenticated connection of Remote Mirror, or the CLI in a Prowl pane that has no agent and that no agent made | Allowed, as today |
  | Prowl → a member: items, and the steps of a workflow that the policy let start | Allowed |
  | A member → itself: `prowl workflow run` with its own pane as the source | Allowed; the roles of the run can be new panes or, in a gate, seats |
  | A member → a member of the same Mission | `prowl message`; from the lead also tasks. The other paths are refused, and the error names the correct command |
  | The parent → the lead, and the lead → the parent (a coordinator too) | Tasks and replies down, reports up; nothing else |
  | A member → each other agent: a member of another Mission, a different coordinator, an agent in no Mission | Refused |
  | Each other agent, or a caller that Prowl cannot identify → a member | Refused. Prowl does not assume that an unknown caller is the person |
  | A member starts an agent with `prowl create` | Refused; the error names `mission assign` and `mission start`. Otherwise the limits and the close of the Mission do not see that agent |

- **A pane has the identity of its maker.** A pane that an agent makes (a tab, a split, a pane
  of a workflow) acts for that agent in the policy, also when it holds only a shell. Otherwise a
  member could make a shell pane, type a `prowl` command into it, and act as the person.
- **Actions of the person only.** Four actions are not CLI commands: the answer to a Needs You
  item, a change of a limit, a forced close, and the answer to a task that went to the person
  after its third return. They exist in the app and through the authenticated connection of
  Remote Mirror. These are the brakes of the design, and an agent that is refused tends to look
  for a different way. The policy prevents wrong use; it is not a security boundary against a
  process that attacks the app.
- **A member that Prowl cannot identify.** A member launch must give a process that Prowl can
  identify. For Codex 0.156 and later this is `--no-daemon`: today Prowl adds it only when the
  version check answers in time, and a member launch fails if Prowl cannot add it. For a
  runtime whose commands lose their process ancestry, a member has a token in its launch
  environment. The token names one member and one launch, a new launch revokes it, and it never
  overrides a caller that Prowl identified. Prowl does not accept it from the shared Codex
  daemon, because the environment of that process belongs to the terminal that started it. An
  agent that the person started and that Prowl cannot identify cannot start a Mission; the
  error says how to correct this (start it from a profile, or restart it with `--no-daemon`).
- Prowl does not adapt keys to a runtime and does not wait for a turn end. It records three
  states for each item: queued, delivered, read.
- A task has an ID, and the completion command names it. Thus a member can hold more than one
  task. Today a pane holds one pending dispatch
  ([064.014](../064-agent-completion-signals/014-re-dispatch.md)), and a workflow step is such a
  dispatch too. Thus `prowl workflow run` refuses a source pane or a role pane with a pending
  dispatch, and a step message to such a pane fails. The store separates the two: the receipt of a
  workflow step is its own record, a task does not block a workflow, and neither can complete the
  other. A pane still belongs to one workflow run at a time.
- Items that arrive for one target in a short time go as one line.
- An item has a wake flag. A task, a message, a question, and a returned task start a turn. A
  notice that needs no action (for example "accepted") does not: it goes with the next line
  for that target and is in the inbox until then.
- **Items belong to the member, not to its pane or session.** An item that needs an action and
  that the member did not read is delivered again, with the same ID, one time when the turn of
  the member ends, and one time after each resume or restart.
- A request for work is a task, not a message. A message has no receipt, so no structure
  knows that it is open. The guide and the charter card say so.

### Obligations

An obligation is one thing that one party must do next. Tasks, submissions, gate attempts, and
questions have different lifetimes, so the rules are for obligations, and the state of a member
is derived from them. Obligations have links: a task can serve a task that its giver holds, a
question is about one task, and a forwarded question serves the first question. When a giver
holds more than one task, or an agent has more than one open task, the command must name the link.

| State of the work | Who must act | Legal actions | What wakes the party that must act |
| --- | --- | --- | --- |
| Task held: assigned, working, or returned | The member that holds it | Holder: submit (`done` or `fail`). Giver: cancel, move | The task, or the return with its reason |
| Submission in a gate | Prowl | Giver: cancel the gate | — |
| Submission to adjudicate | The giver. A third return goes to the party above the giver | Return, move, cancel; accept, but not a `fail`; start the gate again | The submission, or the end of the gate. A working giver gets it too |
| Open question: `message --ask`, or a `question` report | The receiver | Receiver: reply, or forward it to the party above it. Sender: withdraw | The question |
| Task settled: accepted or cancelled | Nobody | None. A cancelled task never becomes open again | — |
| Question closed: answered, withdrawn, or no answer | Nobody | None. A late reply arrives as a plain message that names the question | The end of the question wakes its sender, except a withdrawal by the sender |

- **Each action names the version that it saw.** A task ID is a long-lived name; the work behind
  it changes. Thus each state has a number: the assignment (a new number after each return, move,
  or new session of the holder), the submission, and the gate attempt. `task read` gives the
  current numbers, and each command, button, and notice action sends them back. Prowl checks the
  caller, the numbers, and the legal state in one transaction. An action with old numbers
  changes nothing, makes no notice, and answers with the current summary. Thus an "accept" that
  a lead prepared for submission 1 cannot accept submission 2, a late `task done` of an earlier
  session cannot complete the task of a later one, and a repeated command gives the receipt of
  the first one. A command with no task ID works only for an agent that has one open task and
  uses the old single-task protocol; in all other cases it is refused with the list.
- **The nudge.** When the turn of a member ends, Prowl looks at each obligation of that member. It
  sends one nudge that names the obligations that are not excused, and later one notice to the
  party above the member. No agent patrols.
- **Excused.** An obligation is excused only while a linked thing of a different party is open:
  - a held task, while a task that serves it is held by someone else or is in a gate;
  - a held task or an adjudication, while a question about it is open;
  - a question to answer, while the forwarded question is open;
  - a held task, while the holder has open background work. Prowl cannot know which task a shell
    job serves, so this excuses all held tasks, but never an adjudication or a reply. The reason
    line of the Mission shows it.

  Thus a lead that waits for task B must still settle the submission of task A, and a member with
  tasks X and Y that gave away a part of X gets a nudge for Y. A plain message excuses nothing.
- **The end of a wait always wakes.** The submission, the end of a gate, the reply, and "no
  answer" are items that start a turn. When the person cancels or moves a task, the giver gets
  such an item too. After each such item the rule of the nudge applies again.
- **The end of a question.** "No answer": the receiver ended a turn, got its nudge, and did not
  reply or forward. A question to the person has no such end: it stays in Needs You. Prowl withdraws
  a question when its reason is gone: its task is submitted by the sender, settled, or moved; its
  sender is dismissed; or the Mission closes. It then also withdraws the forwarded question and
  removes the item from Needs You.
- **Waiting** is the state of a member that ended its turn, has no obligation that is not excused,
  and has an excused obligation or a submission that a different party must settle.
- **A holder that is not there.** `prowl task return` to a member that is gone or dismissed
  changes nothing, and its error gives the choices: resume the member and return, `prowl task
  move <id> --to <member>`, or cancel. A move gives the task, with its history and the reason,
  to a different holder. The move of a submission counts as a return.
- **Dismiss.** A member with a held task, a submission in a gate, or a question to answer is not
  dismissed; the error lists them. A submission that waits for adjudication does not stop the
  dismiss: the giver owns it. With force, Prowl cancels the held tasks and the gate, and the
  questions to it end with "no answer". The lead cannot be dismissed: close the Mission, or start
  a new session for the lead.
- **Commands are names for transitions.** The table has one implementation in the app. Each command
  that changes an obligation or a member goes through it, with the same checks and the same
  authority, or is refused with the name of the correct command. This includes the general
  commands:

  | Command | On a Mission |
  | --- | --- |
  | `prowl task done` or `fail`, `agents dispatch-complete` | Refused on the brief of a Mission: only the `result` report of the lead submits it, as done or as failed, with the checks of that report |
  | `prowl task move` | Refused on the brief: it belongs to the lead |
  | `prowl agents dispatch-abandon` | The same as `prowl task cancel`: only the giver or the person. Outside Missions it stays as today |
  | `prowl agents resume` | Refused on a member; the error names `mission assign --resume`, which checks the limits |
  | `prowl close` on the pane of a member, from an agent | Refused; the error names `mission dismiss` and `mission close`. The person can close each pane |
  | `prowl workflow cancel` on a gate run | The same as the cancel of the gate: only the giver or the person |

- **The third return goes up the tree**, as a question does: the party above the giver gets it
  as a question with the history of the task, and answers it: return one more time, move, accept
  (not a `fail`), or cancel. Only when the giver is at the root does it become an item in Needs
  You. (Before the reviews of this plan it went straight to the person from each depth, so one
  deep task could stop a tree that runs with no person present.)
- **After each resume, a digest from the obligations.** "Read" is not "done". A lead that read
  a submission and then lost its session has no unread item, and nothing would wake it. Thus,
  after each resume, restart, or new session, Prowl makes one digest item for the agent from the
  table: what it must adjudicate, what it must answer, and what it holds. The digest has one
  line for each obligation, has no line for an excused one, and does not set a read item back
  to unread. Prowl checks the state before it delivers, so a digest never names an obligation
  that ended while the app was closed.
- **A turn that ends with an error of the runtime** (for example a usage limit) is not a normal
  end. It uses no nudge, the Mission shows "problem" with the reason, and the party above gets
  one notice. How each runtime shows such an end is an open question.

### Adjudication and gates

| Layer | Owner | Content |
| --- | --- | --- |
| Structure | Prowl | Each submission must be settled or returned (see Obligations). A task that is returned more than two times goes up the tree. Prowl adds measured facts to each submission. A `result` report is refused while the Mission has open work. |
| Gates | Team file; Prowl runs them | After a member submits: run a workflow to its end. Before a `result` report: the report has the given sections. |
| Judgement | The lead | Is the result sufficient, and what comes next. |

- **Facts of a submission.** Prowl adds what it can measure to each submission: the head
  commit of the worktree, the count of files with changes that are not committed, and the
  members that work at that moment. The adjudicator reads these facts and not a statement of
  the member (spike finding 8). After a gate, Prowl measures them again.
- **A verdict and its coverage are two things.** The head commit and the count of changed files
  are hints: one file can change two times and both stay the same. A gate verdict covers a known
  version only when the review ended on a clean tree; Prowl then saves that commit as the
  reviewed version. In all other cases the coverage is "not verified". At adjudication the
  submission shows the reviewed version, the version at the end of the gate, and the version
  now. When they differ or the coverage is not verified, the old verdict stays in the record,
  and the giver chooses: start the gate again, or accept with a reason.
- **Open work.** Prowl refuses a `result` report while one of these is true: a task that a member
  of this Mission gave (to a member, or to a child Mission) is not settled; a gate runs; a member
  other than the lead works or has open background work; a member has an item that needs an action
  and that it did not read; a question between members is open; the lead has open background
  work. The turn of the lead that sends the report, the task that the report submits, and
  notices that need no action do not count. The lead can force the report; the report then
  shows what was open (spike finding 7).
- **The accept checks again.** Force passes only the check at the send. When the parent accepts
  a `result`, Prowl makes the same check with the state of that moment. With open work the
  accept is refused with the list: the parent settles or cancels that work first. A new task in
  the Mission after the report makes the report old (its submission number no longer matches),
  and the parent gets one notice. Thus no Mission is completed while it holds an obligation.
- **A workflow inside a team is the intended use.** A gate runs the workflow to its end, and
  the lead gets one notice. Its headline is the final verdict, and it links the final summary
  of the workflow before the report of the member, because the gate can change the work after
  the report (spike findings 9 and 11). No "submitted" notice goes to the lead before that.
- **One record for each gate attempt.** The key is the task, the number of the submission, and the
  number of the attempt; the record names the workflow run. A submission has at most one active
  attempt, and only the newest attempt counts: a retry puts the submission back in the gate, and
  the notice of an older attempt then shows the state of the newest one. Old records stay.
  Prowl saves the attempt before the workflow starts, and saves the verdict, the fresh facts,
  and a copy of the final summary in the files of the Mission before it makes the notice. Thus
  a restart does not lose a verdict, and a paused Mission keeps the summary longer than the
  three days of the workflow history. An attempt whose verdict is not yet in the files of the
  Mission protects its workflow run from the cleanup of the history; at launch Prowl first
  copies such verdicts and then cleans. When the files of a run are gone, the attempt ends as
  "no verdict: not saved".
- **A gate that gives no verdict.** The start was refused (for example a limit, or a pane that
  is gone), the run failed, a person cancelled it, or a restart interrupted it. Each case ends
  the attempt as "no verdict" with its reason, and the lead gets the notice. The lead starts
  the gate again or settles the submission. Prowl does not start
  an interrupted gate again by itself, because a workflow can have steps that are not safe to
  repeat. After a restart, Prowl first reads the record of the run: a run that ended before the
  quit gives its verdict.
- **Gates of one member run one after the other**, in the order of the submissions, because a
  pane belongs to one workflow run at a time. This queue is for gates only; it holds no item.
- **Verdicts of Review Loop.** `clean` and `not clean` go to the lead as the verdict of the
  submission. `needs user decision` goes to the lead as a question: in a Mission, the party
  above a member is the lead. The lead returns the task with the answer, accepts it, or sends
  the question up as a `question` report while the submission stays open. Only the root of the
  tree reaches Needs You (spike finding 10). This rule does not move a decision that only the
  person can make: permission prompts, limits, and changes to a team protocol or a repository
  `AGENTS.md`. A question has a kind: "the party above must judge" or "the person must
  approve"; the second kind goes to the person from each depth, and a lead cannot answer it.
- **Panes of a workflow.** A pane that a gate workflow starts, or a workflow that a member
  starts, belongs to the Mission. It counts for the limits, and the close of the Mission closes
  it. A workflow role can bind to a seat; then the gate uses the member of that seat, and the
  workflow cannot close that pane or start a different one in its place.
- **An ad hoc team can have gates.** The rules of a gate are in Prowl; a team file is one way
  to set them. `prowl mission start --adhoc … --gate <seat>=<workflow>` sets a submit gate with
  no file. The team that the spike proved (an ad hoc team with Review Loop as a gate) thus needs
  no team definition.

### Mission lifecycle

States: running, paused, interrupted, completed, closed, archived.

- **Running** includes a Mission whose `result` report is not adjudicated. A returned result
  changes no Mission state.
- **Completed**: the parent accepted the `result` report. The panes stay. A new task makes the
  Mission run again.
- **Closed**: an explicit action of the parent or the person (CLI, Mission panel, sidebar). It
  dismisses all members and closes their panes, with the close protection of today. Without force,
  Prowl changes nothing and lists what stops the close: tasks that are not settled, open
  questions, a gate that runs, child Missions that are not closed, and panes with protected work.
  With force, Prowl closes the child Missions first, cancels the gates and the open tasks, and
  then closes the panes. A closed Mission can be reopened: each member starts again with its saved
  session. It has no open task then; the parent gives a new one.
- **Archived**: the final state. Only a summary stays in the history.
- A completed Mission with no activity for three days closes, with a reminder one day before.
  A closed Mission is archived after three days. Running, paused, and interrupted Missions are
  never changed automatically. A timer never forces: when something stops the close, the
  Mission stays completed and Prowl tries again the next day.
- **Paused**: Prowl delivers no item, starts no member, and starts no gate. A turn that runs
  continues to its end. A gate that runs continues to its next step message and waits there.
  The text of the person is not held. New tasks and reports go to the queue. The person ends a
  pause; after the wake breaker, this also sets the breaker back to zero.
- A Mission does not own its worktree. On archive, if the Mission made the worktree and the
  check of [100](../100-merged-worktree-cleanup/000-plan.md) finds no work that exists only in
  it, Prowl archives the worktree. In all other cases Prowl does not touch it, and it never
  archives a worktree that has a live agent or that a different Mission uses.
- **A Mission protects its worktree.** A Mission *uses* its worktree until it is closed. Each path
  that archives or deletes a worktree asks one guard: the sidebar, the cleanup sheet of
  [100](../100-merged-worktree-cleanup/000-plan.md), the CLI, and the automatic action after a
  merged pull request, which today asks nobody
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+GithubIntegration.swift`). An
  action of the person shows the Missions and offers to close them first. A CLI command fails with
  the list. A closed Mission holds nothing; its reopen fails when the worktree is gone. The guard
  exists from the first slice that can start a Mission. It also works in the other direction: a
  start, a reopen, and a resume are refused on a worktree that is in an archive or a delete, and
  the check and the registration of the use are one serial step. A worktree ID is its path, so a
  Mission saves which worktree it started in (repository, branch, creation time); when a
  different worktree is at that path later, Prowl does no automatic action and does not resume.
- **An automatic action is never kept for later.** While a Mission uses the worktree, the action
  does not run. When the last Mission closes, Prowl decides again from the facts of that moment:
  the setting is still on, the pull request of the branch that is checked out now is merged, no
  Mission and no live agent uses the worktree, and the check of
  [100](../100-merged-worktree-cleanup/000-plan.md) finds no work that exists only in it. If one
  is false or not known, the worktree stays, and the person can use the cleanup sheet.
- The lead decides the session of a member for each assignment: continue the same session,
  start a new session for the seat, or dismiss the member. Each Mission starts with a new
  session for its lead.
- **A member whose pane closes is gone**, the lead included. Its tasks stay open and its items
  wait in its inbox. The party that gave its tasks gets one notice. When the lead is gone, the
  parent gets the notice also if no task is open, the members continue their work, and the
  parent or the person can start the lead again. When the parent is an agent that is gone, the
  reports of the child Mission wait for it, and one item goes to Needs You; rule 7 applies.
- After an app restart all agent processes are gone. A running or paused Mission is
  interrupted, and **Resume** starts each member again with its native session and delivers the
  queue. A resume of a tree starts the coordinator first, then each Mission from the top down.
  The reason of a pause is saved, and a resume of sessions does not end a pause of the person. A member whose runtime cannot resume starts with a new session, its charter, and its
  open tasks, and the lead gets a notice. Resume and reopen are one operation for the limits:
  when not all members fit, Prowl starts none of them. When one start fails, that member is
  gone and the others continue.

### Limits and controls

An agent starts a Mission without approval. Limits bound the growth.

| Limit | Default | When reached |
| --- | --- | --- |
| Depth of the tree | 3 levels of Missions | The start is refused. |
| Members in one Mission | 6 | The start is refused. |
| Live Mission members, all Missions | 20 | The start is refused. |
| Wake breaker | High; normal use does not reach it | The Mission pauses; an item goes to Needs You. |

"Live" counts members of Missions only, idle members included, dismissed and gone members and
coordinators not. Prowl checks the limits at each start of a pane of a Mission: a member on
demand, a gate, a resume, a reopen. A start that is refused loses no work: the task or the
submission stays in its state, and the party that asked gets the reason and can try again after it
dismissed a member or got a higher limit. Each limit is a global setting. An agent can ask for
more; the request is an item in Needs You with three answers: this one time, for this Mission, or
no. Two switches: **Pause All Missions**, and an optional "an agent needs my approval to start a
Mission" (default off).

### Team definitions

A bundle `<id>.pwlteam/` holds `team.yaml`, one charter for each seat, and a protocol text.
Sources are the same as for workflows: bundled (`prowl.*`), user
(`~/.prowl/config/teams/`, synced), and repository (`<repo>/.prowl/teams/`). A seat names no
profile. Prowl binds each seat to a local profile at start, with the rule of a workflow launch
role (`docs-ai/063-agent-workflows/dsl-spec.md`). A Mission keeps a frozen copy of its bundle.
The process is text for the lead; Prowl enforces the structure, the gates, and the limits.

The charter of a seat must stay after a context compaction. Claude Code gets it with
`--append-system-prompt-file`. Codex gets it with `-c developer_instructions=…` (to be
verified). Other runtimes get the seat name and a re-read command in each task line.

A profile without a Dedicated Home can hold a seat and has Prowl memory. It has no instructions
or skills of its own, because a runtime loads those from its home. A later slice adds "clone
this profile with a Dedicated Home".

### Memory

| Memory | Content | Store | Key |
| --- | --- | --- | --- |
| Personal | How this profile works; what the user prefers | `config/memory/profiles/<profile-uuid>/` | The UUID of the profile |
| Team | What the team learned about its own cooperation | `config/memory/teams/<team-key>/` | The source of the team and its ID |
| Project | Rules and traps of one project | `config/memory/projects/<project-id>/` | The normalized `origin` URL |

- **One tree, one layout.** All Prowl memory is in `~/.prowl/config/memory/`, and each store has
  the same layout: one file for each fact, and `archive/` for the retirement records. The store
  code, the index, the removal rules, the Settings list, and the sync rules know one thing, "a
  folder is a store"; the three kinds differ only in their key.
- **Memory is not inside a definition.** A profile folder holds files that Prowl and a compiler
  write (`profile.json`, instructions, skills), and a team bundle must pass validation. Facts that
  agents write stay out of both. A store follows its owner through the key: the UUID of a profile
  and the ID of a project are the same on each Mac. A copy or an export of a profile folder does
  not carry its memory.
- **A store whose owner is gone stays.** When a profile or a team is deleted, Prowl keeps its
  store, and Settings shows it as "no owner" with the actions delete and move to a different
  owner. A wrong delete of memory cannot be undone, so it is never automatic.
- The project ID is the normalized `origin` URL (`host/owner/repo`). A fork and its upstream are
  two projects. A repository without `origin` has local memory only, in
  `~/.prowl/state/memory/projects/`, unless the person gives it an ID. The parser of
  `App/Sources/Clients/Git/GitRemoteWebInfo.swift` is the starting point.
- The team key names the source of the team and its ID: `prowl.*` for a bundled team, `user`
  and the ID, or the project ID and the ID for a repository team. Thus bundled, user, and
  repository teams have stores of the same kind, and two teams with one ID do not share their
  memory. A team with no definition (ad hoc) has no team memory.
- A write is effective at once, with no approval. Each fact is one file with its source
  (profile, Mission, task, time). A generated `MEMORY.md` index (one line for each fact, 200
  lines) is what a member gets at launch. Each Mac makes the index in `~/.prowl/state/memory/`,
  with the same three folders as the config tree; it does not sync.
- Three levels of removal: out of the index (automatic, least recently read first), retired (any
  agent can retire a fact with a reason), deleted (the person, or the tidy step). A fact can
  have an expiry date.
- **Two Macs.** `prowl sync` stops on a conflict, so the normal operations of agents must not
  make one. An agent never changes a fact file. To correct a fact, it adds a new one and
  retires the old one. A retirement is a new file with a unique name in `archive/` that names the
  fact, its reason, and the agent; two Macs can retire one fact and each file stays. An expired
  fact is out of the index by its date; Prowl writes nothing. Only an edit by the person or a
  tidy step can conflict, and that is an ordinary sync conflict.
- **A project can stay on this Mac.** Project memory syncs with the config repository, so the
  facts of each project, and its name, go to the remote of that repository. Each project has a
  switch "keep the memory of this project on this Mac"; its store is then in
  `~/.prowl/state/memory/projects/`, as for a repository with no `origin`. The default is
  synced.
- Each line of an index names the source of its fact (profile and date). A fact that an agent
  wrote is information, not an instruction or an approval; the injected text says so.
- A change to a team `protocol.md` or to a repository `AGENTS.md` needs the approval of the
  person.
- Tidy ("dreaming") is an explicit bundled workflow, not in the first version.

### Storage

| Data | Location | Synced |
| --- | --- | --- |
| Team definitions | Files, `~/.prowl/config/teams/` | Yes |
| Personal, team, and project memory | Files, `~/.prowl/config/memory/` | Yes |
| Missions, members, tasks, items, delivery state, Needs You | SQLite, `~/.prowl/state/coordination.sqlite` | No |
| Briefs, reports, message bodies, gate summaries, frozen bundles | Files, `~/.prowl/state/missions/<id>/` | No |
| Memory indexes; memory of a repository with no `origin` | Files, `~/.prowl/state/memory/` | No |

The app is the only writer of the database; the CLI uses the socket. One app process owns the
coordination state of a data folder: it holds a lock, and a second instance on the same folder
(a Debug build next to the release app) turns the coordination features off and says so. Only
the owner can mark the work of an earlier process as interrupted. A body is written first, as a
file with a unique name; the rows that point to it are committed after that, so a failed write
publishes nothing and a file with no row can be removed. A row holds facts and
pointers; text that an agent or a person reads is a file. The index and the state of workflow
runs move into the same database in a separate slice; run content stays in files, and old
runs expire (history keeps three days).

### Surfaces

UI principles: the Mission is the unit of attention and has one row in each surface; all
surfaces show one summary (a roll-up state and one reason line); a surface is quiet while a
Mission runs normally; a drill-down does not leave the view.

- **CLI**: `prowl worktree`, `prowl message`, `prowl inbox`, `prowl task`, `prowl mission`,
  `prowl team`, `prowl memory`. Each line that Prowl types ends with the next command, as
  workflow lines do. The contracts follow `docs-ai/013-prowl-cli/contracts/`.
- **Guidance for agents**: a member gets a short protocol card with its charter and needs no
  skill in its home. A lead reads `prowl team guide`, which the app prints, so that the guide
  and the commands are one version. The bundled `prowl-team` skill is a short entry for an
  agent that starts Missions. The general `prowl-cli` skill is not given to members: its pane
  commands are outside the channels of a Mission.
- **Mission summary**: roll-up states needs you, problem, running, waiting, completed.
  "Waiting" is new: a member that ended its turn and waits for another party is not Done.
- **Sidebar**: one collapsed row for each Mission under its worktree, with member avatars; an
  agent without a Mission is a row too. The order of worktrees does not change.
- **Active Agents and Agent Island**: one row for each Mission, not one for each member. The
  counts of the island count rows. Attention cells: items for the person, members on a
  permission prompt, completed Missions.
- **Reminders**: a turn of a member in which the person typed no text produces no Done mark and
  no notification when it ends. When the person submitted text at any time in the turn, also
  after a delivery started it, the turn keeps the behavior of today. A workflow that runs as a
  gate sends no notification of its own: its end and its problems go through the Mission.
- **Agents popover and Command Palette**: start a team, with the admission rules of workflows.
  No new permanent toolbar item.
- **Mission panel and toolbar status item**: members, tasks and their states, child Missions,
  timeline, pause, close, reopen. A gate workflow is a part of the Mission summary.
- **Needs You**: in the bell popover; questions with a reply field, results, requests. An item
  is open until the person answers it. A view of the popover marks notifications as read, as
  today, and does not close an item.
- **Two Missions in one worktree** (a forced start, or a completed and a running Mission): each
  has its row. The toolbar shows the Mission of the focused pane, else the one with the most
  urgent roll-up state, and the panel has a list of the others.
- **Tabs and Shelf**: the tab of a member has its seat name and profile icon.
- **Settings › Agents › Teams**: the list by source and the editor.

## Alternatives & decisions

| Decision | Alternatives | Reason |
| --- | --- | --- |
| Names: Agent Team, Mission | Work Group / Deployment; Crew | "Group" is the name of repository groups in the sidebar. Decision of onevcat, 2026-12-20. |
| One Mission has one worktree | A Mission with many worktrees | The tree, the sidebar, and the one-writer rule become simple. |
| Deliver at once; the runtime decides | Wait for the turn end; a steer option with keys for each runtime | Decision of onevcat: Prowl keeps the state correct and does not control how an agent takes input. |
| Sessions of members: the lead decides | Fixed "persistent" or "per task" in the team file | Rework needs the old context; unrelated work does not. |
| Adjudication and gates in Prowl | Only prompt text | A model that must remember a fixed step is not reliable. |
| A gate runs the workflow to its end | Each review round goes to the lead | Fewer wakes; a workflow is trusted. |
| `needs user decision` of a gate goes to the lead | Straight to Needs You | The lead is the "user" of a member, and the person speaks to one agent. In the spike the lead had the answer in 13 s. |
| Measured facts on each submission; refusal of a result with open work | Trust the report | In the spike a report said "the working tree is clean" while a member still wrote. |
| Three kinds of memory | Personal and team only | Project knowledge must reach each agent in the project. |
| Project memory in the config folder | In the repository; in `~/.prowl/repo/<name>-<hash>/` | A branch hides it from other worktrees; the hash directory is local and keyed by path. |
| Memory writes with no approval, three removal levels | An approval queue | Approval returns small decisions to the person. |
| The lead is the only spokesperson | A `spokesperson` field in the team file | Only the parent and the lead speak across the boundary. A second voice needs rules for who answers. |
| A gate with no verdict goes to the lead | Start an interrupted gate again after a restart | One path for four cases (refused, failed, cancelled, interrupted), and no step runs two times without a decision. |
| One table of obligations | Rules for each of tasks, gates, and waiting agents | The reviews of this plan found the same gap three times: a rule for a full member where the owner was one task, one submission, or one attempt. |
| General commands go through the Mission transitions | Checks only in the new commands | `task done`, `dispatch-complete`, `dispatch-abandon`, and `agents resume` could go around the checks of a report, the giver, and the limits. |
| A deferred cleanup decides again | Run the old confirmed action after the close | The merge can be days old. The branch, the files, and the users of the worktree can be different. |
| The speaker policy checks both ends | Check only the pane of the target | A member could speak to each agent outside its Mission. |
| Receipts of workflow steps are separate from tasks | Keep one pending record for each pane | A member with a second task could not enter its gate. The start of the review of this plan failed with `DISPATCH_PENDING` for this reason. |
| One memory tree, `config/memory/`, with a store for each key | `profiles/<uuid>/memory/`, `<id>.pwlteam/memory/`, and `projects/<id>/memory/` | Decision of onevcat, 2026-12-20. One layout gives one implementation and one sync rule; profile folders hold compiled files; bundled and repository teams have no writable bundle in the config folder. |
| Each action carries the numbers of the version that it saw | Check only the task ID and the state | Three independent reviews found the same failure: a prepared accept, an old button on the phone, or a late command of an earlier session acts on work that nobody read. |
| A digest from the obligations after each resume | Deliver unread items again | An item that was read and not handled has no unread mark, and no turn end comes after a quit. |
| The accept of a result checks open work again | Check only at the send | A forced report and a later accept gave a completed Mission with a working member. |
| The coordinator is durable and resumes with its tree | Only members have a saved identity | The main use is one agent that the person speaks to, and each app update is a restart. |
| Person-only actions are not CLI commands; a pane has the identity of its maker | A CLI in a pane with no agent is the person | A member could make a shell pane and act as the person. |
| An empty brief for a Mission that the person starts | A Mission with no task from its parent | The lead had nothing to submit, and the person had nothing to accept. |
| The third return goes up the tree | Straight to Needs You (first decision) | The same reason as for `needs user decision`: only the root reaches the person. Decision of onevcat after the reviews, 2026-12-20. |
| An ad hoc team can have gates | Gates only in team files (first decision) | The spike proved this pair, and it must not wait for team definitions. Decision of onevcat after the reviews, 2026-12-20. |
| The worktree guard ships with the first Mission | With the lifecycle slice | A merged pull request archives the worktree of a Mission that works. |
| SQLite for coordination state | JSON files; one JSONL log for each Mission | Claims, deliveries, and receipts change together, and the state must survive a restart. |
| Push from the host, pull by the agent | Polling; a patrol agent | See the research in [proposal.html](proposal.html), section 17. |
| Limits with no approval | Approval for each start | The aim is less work for the person. |

## Open questions

- The behavior of a seat charter after a context compaction in Codex.
- The default of the wake breaker. First data: the spike woke its lead 6 times in 3 h 23 min.
- The folder trust behavior of Claude Code and Codex in a new worktree (slice A9 records it).
- How a workflow role binds to a member of the Mission (for example the reviewer seat) and
  not to a new pane. See slice C3d in [slices.md](slices.md).
- How does each runtime show a turn that ends with an error (a usage limit), and can Prowl
  tell it from a normal end?
- The exact table schema. The slice that adds the store defines it.

## Amendments

- Updated 2026-12-20: three independent reviews of the plan. They added: version numbers on
  each action, the digest after a resume, the second check at the accept of a result, a durable
  coordinator, person-only actions, the empty brief, the early worktree guard, gates for ad hoc
  teams, and the third return up the tree. The delivery plan now has a test scaffold (stub
  agents, recorded scenarios) and four releases — see [slices.md](slices.md).
- Updated 2026-12-20: protocol spike before implementation; 16 findings. It changed the
  delivery rules (no hold in a gate, wake flag, background work), the adjudication rules
  (measured facts, refusal of a result with open work, the route of `needs user decision`),
  and the slices — see [002-protocol-spike.md](002-protocol-spike.md).
- Updated 2026-12-20: A1a adds the experimental `prowl worktree create` command.
  See [004-worktree-create.md](004-worktree-create.md).
- Updated 2026-12-20: A1b adds the experimental `prowl worktree archive` command.
  See [005-worktree-archive.md](005-worktree-archive.md).
