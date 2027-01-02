# 103 — Agent Teams and Missions: Plan

| | |
| --- | --- |
| **Status** | In progress. Release 1 shipped in v2026.12.27 and is accepted (G1). Releases 2 to 5 are planned; the next slice is B1a |
| **Anchor date** | 2026-12-20 |
| **Primary PRs** | #1251 (this plan), #1256 (a team as a lasting place). See also #1336 [coordination receipts](033-coordination-receipts.md), [recently closed Missions](043-recently-closed-missions.md), [Mission activity](044-mission-activity.md), and [close timers](046-mission-close-timers.md). The PRs of each slice are in the **Status** column of [slices.md](slices.md) |
| **Related** | [053-agent-profiles](../053-agent-profiles/000-plan.md), [063-agent-workflows](../063-agent-workflows/000-plan.md), [064-agent-completion-signals](../064-agent-completion-signals/000-plan.md), [090-agent-composer-adapters](../090-agent-composer-adapters/000-plan.md), [100-merged-worktree-cleanup](../100-merged-worktree-cleanup/000-plan.md), [101-portable-config-directory](../101-portable-config-directory/000-plan.md), [102-config-sync-command](../102-config-sync-command/000-plan.md), `docs/components/cli.md`, `docs/components/workflows.md` |

This entry has four more files:

- [slices.md](slices.md) — living delivery plan: the test scaffold, five releases, and each PR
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

The discussion of 2026-12-21 made this more exact. "Prepared" is about structure: who must act
next, what must be adjudicated, and where the limits are. It is not about process. Prowl gives
the mechanisms that an agent cannot make for itself: delivery, durable state, adjudication,
gates, limits, and a shared place to write. How a team divides its work is its own. A team is a
lasting place, as a channel is in a chat tool: its members, its protocol text, and what it
learned. A Mission is one piece of work in that place, as a thread is in a channel.

## Goals

- **Agent Team**: a lasting place for work, as a channel is in a chat tool: seats with their
  Agent Profiles, a protocol text, optional gates, and a store for what the team learned. A team
  starts small. An agent makes a team ad hoc from Agent Profiles, with no file; when the team
  works, one command or one click saves it. A saved team is a bundle that syncs with the config
  folder. Charters for each seat, teams that travel with a repository, bundled teams, and an
  editor come last, when real use shows what repeats.
- **Mission**: one piece of work of a team in one worktree, as a thread is in a channel, with
  one parent. Missions make a tree with the person at the root. From the outside a Mission is
  the same as one agent: a task goes in, and reports come out through one seat.
- **Notes in each Mission.** Tasks, messages, and reports are between two parties. Notes are
  for all: each member can add one, each agent of the tree can read them, and a note wakes
  nobody.
- **Teams that learn.** A team gets better with use. Each brief that ends leaves a record in
  the store of its team, which Prowl writes, and agents add facts. A later Mission of the team
  reads both. The sessions of members do not carry this: each Mission starts its members again.
  The proof is a change in what a new session does, not a file that exists (see the acceptance
  of release 3 in [slices.md](slices.md)).
- **No polling and no blocking.** Prowl delivers each item at once and records its state. An
  agent ends its turn and Prowl wakes it.
- **Adjudication is structure, not prompt text.** A submitted task must be accepted or
  returned. Fixed steps are gates that Prowl runs. Only the judgement stays with the lead.
- **Durable.** Missions, members, tasks, and items survive an app restart, and members can be
  resumed with their native sessions.
- **Visible.** The sidebar shows the agents and Missions in each worktree. One durable list
  holds the items that need the person.
- **Portable people.** Profiles, teams, and three kinds of memory sync between Macs. The
  records of a project stay on one Mac until the person lets that project sync them.
- **Building blocks.** Each layer is useful without the layer above it: primitives, then ad
  hoc Missions, then saved teams with their memory, then team definitions in depth.
- **Accepted by tests.** The work is large, and the person does not read each line. A scaffold
  with scripted stub agents and recorded scenarios accepts each slice with no real model; a real
  run is needed one time for each release. The scaffold is infrastructure of the project and
  serves later features too.

### Non-goals

- A second step language. Fixed procedures stay workflows; a gate starts a workflow.
- Free messages across Missions. Only the parent and the lead speak across the boundary. Notes
  are not messages: an agent of the same tree can read them, and they wake nobody.
- A kanban board as the primary surface.
- An agent that answers the permission prompt of another agent (first version: the person only).
- A fixed role hierarchy in the product. Bundled teams are examples.
- A fixed process for a team. Prowl enforces the structure, the gates, and the limits; the
  protocol text of a team is text for its agents.
- A session of an agent that lives in more than one Mission. What a team keeps is in its store.
- Integration with the team features of one runtime (for example Claude Code agent teams).
- A change to the memory of a runtime. Native memory stays in use next to Prowl memory.
- Sync of coordination state. It is local to one Mac.

## Design / Approach

### Terms

| Term | Meaning |
| --- | --- |
| Agent Profile | The person: runtime, model, home, instructions, skills, memory. Exists; memory is new, and so is a description for those who choose a member (see [The person and the position](#the-person-and-the-position)). |
| Agent Team | A lasting place: seats, a protocol text, optional gates, and a store with facts and records. A bundle `*.pwlteam`. An ad hoc team has no bundle and no store until it is saved. |
| Protocol text | The text of a team that each of its members gets as an instruction. An ad hoc Mission can have one for that Mission only. A new or changed protocol text of a saved team needs the approval of the person. |
| Seat | A position in a team: its name, its profile or a rule that finds one, and who it reports to. A charter for the seat is optional. |
| Mission | One piece of work of a team in one worktree, with one parent. |
| Member | An agent that holds a seat in a Mission. It has a durable name and a saved native session. |
| Task | Work that one party gives to another. It is submitted, then accepted or returned. Extends `dispatch`. |
| Message | Text between members of one Mission. No receipt. With `--ask` it is a question and expects a reply. |
| Notice | An event that Prowl writes to the inbox of a member. |
| Note | Text that a member adds to the notes of its Mission. It has no target, no receipt, and no wake. Each agent of the same tree can read it. |
| Record | What Prowl saves when a brief ends: the brief, the result, the adjudication, the gate verdicts, and the notes of that brief. It is on this Mac first; it goes to the config folder only for a project that syncs its records. |
| Report | A message from the lead to the parent: `progress`, `question`, or `result`. |
| Gate | A fixed step that a team declares (in its file, or with `--gate` at an ad hoc start) and Prowl runs. |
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
   it can speak to agents that are in no Mission, as today. A coordinator is durable: New
   Mission saves it before its agent starts, and a different agent is saved when it starts its
   first Mission. Prowl refuses to start a Mission when it does not know the native session of
   the coordinator (the error says how to correct this). Thus an app restart does not cut
   the root from its tree.
3. Only two parties speak across the boundary of a Mission: the parent and the lead. Tasks and
   replies go down. Reports go up, and only the lead sends them. A team file cannot name a
   different spokesperson. To read the notes of a Mission is not to speak (see Notes).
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
  names a pane as a role. `prowl read` and `prowl agents read` stay open for diagnosis, and
  `prowl mission notes` reads the notes of each Mission of the same tree (see Notes).

  | Sender → target | Result |
  | --- | --- |
  | The person → a member. The person is: keys in the pane, the authenticated connection of Remote Mirror, or the CLI in a Prowl pane that has no agent and that no agent made | Allowed, as today |
  | Prowl → a member: items, and the steps of a workflow that the policy let start | Allowed |
  | A member → itself: `prowl workflow run` with its own pane as the source | Allowed; the roles of the run can be new panes or, in a gate, seats |
  | A member → a member of the same Mission | `prowl message`; from the lead also tasks. The other paths are refused, and the error names the correct command |
  | The parent → the lead, and the lead → the parent (a coordinator too) | Tasks and replies down, reports up; nothing else |
  | A member → each other agent: a member of another Mission, a different coordinator, an agent in no Mission | Refused |
  | Each other agent, or a caller that Prowl cannot identify → a member | Refused. Prowl does not assume that an unknown caller is the person |
  | A member → a shell pane with no agent, with `prowl send` or `prowl key` | Allowed only into a pane that the member made. A command that it types into a shell of the person would run as the person |
  | A member starts an agent with `prowl create` or `prowl agents resume` | Refused; the error names `mission assign` and `mission start`. Otherwise the limits and the close of the Mission do not see that agent |
  | A pane that a member made, with or without an agent → each target | The limits of the member, and none of its authority: it does not speak, start an agent, or settle a task. A pane of a workflow uses `workflow deliver` and the read commands |
  | The person, with the CLI in a Prowl pane that has no agent → a task | `task accept` and `task return` of a result are allowed. An answer to a Needs You item, an approval, and the answer after a third return are not: they are in the app and on the phone, and no CLI command does them |

- **A pane has the identity of its maker.** A pane that an agent makes (a tab, a split, a pane
  of a workflow) acts for that agent in the policy, also when it holds only a shell. Otherwise a
  member could make a shell pane, type a `prowl` command into it, and act as the person.
- **Actions of the person only.** Four actions are not CLI commands: the answer to a Needs You
  item, a change of a limit, a forced close, and the answer to a task that went to the person
  after its third return. They exist in the app and through the authenticated connection of
  Remote Mirror. These are the brakes of the design, and an agent that is refused tends to look
  for a different way. Two things have the word "force" and are not the same: a forced `result`
  report is a command of the lead, and the accept checks the open work again; a forced close of
  a Mission is an action of the person, and no slice gives an agent a command for it, also not
  for a short time. The policy prevents wrong use; it is not a security boundary against a
  process that attacks the app.
- **A member that Prowl cannot identify.** A member launch must give a process that Prowl can
  identify. For Codex 0.156 and later this is `--no-daemon`: today Prowl adds it only when the
  version check answers in time, and a member launch fails if Prowl cannot add it. For a
  command that lost its process ancestry, Prowl uses the session of the process. When this shows
  no pane, a token in the launch environment of a member gives the caller the limits of that
  member and none of its authority, because each process of the user can read it. The token names
  one member and one launch, a new launch revokes it, and it never overrides a caller that
  Prowl identified. Prowl does not accept it from the shared Codex daemon, because the
  environment of that process belongs to the terminal that started it. An agent that the person
  started and that Prowl cannot identify cannot start a Mission; the error says how to correct
  this (start it from a profile, or restart it with `--no-daemon`).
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

### Notes

Each of the four channels has a target and is between two parties. Thus a reviewer does not
know what the developer and the lead said, and each member sees only its own part of the work.
A broadcast is not the answer: it wakes each member and mixes their contexts. Notes are the
place of a Mission that all its members read: written when a member has something that others
can need, and read when a member wants it (decision of 2026-12-21).

- `prowl mission note --text - [--task <id>]` adds one note to the Mission of the caller.
  `prowl mission notes [--mission <id>] [--since <number>]` reads them. A note has a number
  in its Mission, its author (the name and the seat of the member), its time, the brief that
  was open when it was written, and, optionally, the task that it is about.
- **A note has no target.** Prowl delivers nothing for it: no line, no item, no receipt, and no
  wake. A note makes no obligation and excuses none, and it is not open work for a `result`
  report. A request for work is a task, and a question is a message with `--ask`; the card says
  so.
- **A reader finds notes when it reads its work.** `prowl task read` and `prowl inbox read`
  name the count of notes of the Mission of the caller that the caller did not read, with the
  command. No agent polls. The notes of other Missions of the tree are not in this count: a
  reader asks for them with `--mission`. Prowl saves how far each member read in each Mission.
  A member that resumes continues from there; a new member starts at zero.
- **Who writes.** Each member of the Mission. The parent and the person speak to a Mission with
  a task, a reply, or text in a pane, as before.
- **Who reads.** Each member of the Mission, each agent of the same tree (the Missions above,
  below, and next to it, and the coordinator), and the person. Rule 3 covers text that wakes a
  party or needs an answer; a note does neither. Thus a child Mission in a second worktree
  sees what the Mission next to it found, and nobody is interrupted. An agent outside the tree
  is refused. A reader of a different Mission cannot write there and cannot answer for a
  member. After the person gives a Mission a new parent, Prowl decides the access from the new
  tree.
- **A note is information** from a different agent, not an instruction or an approval. The
  output of `mission notes` says so and names the author of each note. A parent adjudicates
  from the submission and the reports of a Mission, not from its notes: from the outside a
  Mission is still one agent. The guide says so.
- A note has a size limit. Longer content is a file in the worktree, and the note names it.
- An ad hoc Mission has notes too.
- **Notes are written in the Mission and kept by the team.** While the Mission works, its notes
  are in the files of the Mission on this Mac. When a brief ends, Prowl copies the notes of
  that brief into its record (see Memory). A returned result does not end a brief, so it does
  not cut the notes. A Mission that does ten briefs thus has ten records, and each note is in
  one of them. A note that was written while no brief was open stays in the Mission and is in
  no record. Notes of the team alone would mix the Missions that run at the same time; notes of
  the Mission alone would be gone with it.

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
  - a held task, while a question of its holder about a task that serves it is open;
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
  are hints: one file can change two times and both stay the same. Prowl measures the worktree
  at three times: when the run sets the verdict (the last review), when the gate ends, and at
  the adjudication. A workflow can do more steps after its last review (Review Loop writes a
  summary), so the end of the gate is not the time of the review. A gate verdict covers a known
  version only when the tree was clean at the time of the verdict; Prowl then saves that commit
  as the reviewed version. In all other cases the coverage is "not verified". At adjudication
  the submission shows the three versions. When they differ or the coverage is not verified,
  the old verdict stays in the record, and the giver chooses: start the gate again, or accept
  with a reason.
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
  above a member is the lead. Only a verified `clean` verdict allows acceptance without a
  reason. The lead returns the task with the answer, accepts it with a reason, or sends
  the question up as a `question` report while the submission stays open. Only the root of the
  tree reaches Needs You (spike finding 10). This rule does not move a decision that only the
  person can make: permission prompts, limits, and changes to a team protocol or a repository
  `AGENTS.md`. A question has a kind: "the party above must judge" or "the person must
  approve"; the second kind goes to the person from each depth, and a lead cannot answer it.
- **Panes of a workflow.** A pane that a gate workflow starts, or a workflow that a member
  starts, belongs to the Mission. It counts for the limits, and the close of the Mission closes
  it. A gate closes its own launched role panes when the attempt ends, keeping them open
  while the run needs attention. A role can bind to a seat; then the gate uses that member, and the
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
- **Archived**: the final state. Only a summary stays in the history. The records of the
  briefs of a saved team are in the store of the team and stay there. An ad hoc Mission has its
  records in its own files, and they go away with the archive: `team save` works until then,
  and the reminder before an automatic close names that date.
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
  exists before a person can start a Mission on a real folder: until the slice of the guard
  merges, only Debug builds and the acceptance runner can start one. It also works in the other direction: a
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
| Wake breaker | 20 consecutive automatic wakes without progress in 60 minutes | The Mission pauses; an item goes to Needs You. |

"Live" counts members of Missions only, idle members included, dismissed and gone members and
coordinators not. Prowl checks the limits at each start of a pane of a Mission: a member on
demand, a gate, a resume, a reopen. A start that is refused loses no work: the task or the
submission stays in its state, and the party that asked gets the reason and can try again after it
dismissed a member or got a higher limit. Each limit is a global setting. An agent can ask for
more; the request is an item in Needs You with three answers: this one time, for this Mission, or
no. Two switches: **Pause All Missions**, and an optional "an agent needs my approval to start a
Mission" (default off).

### Teams

A team is a lasting place, and a Mission is one piece of work in it (decision of 2026-12-21).
A chat tool has the same two levels: a channel has its members, its description, and its
history, and a thread is one topic in it.

| | Team | Mission |
| --- | --- | --- |
| Is as | A channel | A thread |
| Lives | Until the person deletes it | From its start to its archive |
| Holds | Seats and their profiles, a protocol text, gates, and the store: facts and records | One worktree, members with their sessions, tasks, items, and notes |
| Synced | The bundle and the facts. The records only for a project that syncs them | No |

- **One difference from a channel.** In a chat tool an agent is one continuous identity in each
  thread. In Prowl each Mission starts its members again, and two Missions of one team that run
  at the same time are two sets of sessions that do not know each other. Thus what a team
  learned is in three places only: the personal memory of each profile, the store of the team,
  and the memory of the project. No rule of this plan depends on a session that lives longer
  than its Mission.
- **A team grows in three steps.**
  1. *Ad hoc.* `prowl mission start --adhoc` makes a team from profiles. It has no file and no
     store. `--protocol -` gives it a protocol text for this Mission only: Prowl freezes it at
     the start, and each member of the Mission gets the same text, also a member that starts
     later.
  2. *Saved.* `prowl team save <mission> --as <id>` writes the seats of an ad hoc Mission with
     their profiles, its protocol text, and its gates as a bundle, and the team gets a store.
     Thus the team that is saved is the team that worked. A saved team starts by its name, from
     the CLI and from the UI. This is the main form of a team, and the entry that the person
     understands at once: a team that worked, with a name.
  3. *In depth.* A charter for each seat, a seat that names no profile and binds at start (a
     team that travels with a repository), gates with named values, workflow roles that bind to
     seats, bundled teams, and the editor. These come last. Their scope is decided again from
     what the saved teams of real use repeat: a template made before that use is a guess.

A bundle `<id>.pwlteam/` holds `team.yaml`, a protocol text, and, optionally, one charter for
each seat. The protocol text is what the description of a channel is. Sources are the same as
for workflows: bundled (`prowl.*`), user (`~/.prowl/config/teams/`, synced), and repository
(`<repo>/.prowl/teams/`). A seat of a saved team names its profile; the UUID of a profile is the
same on each Mac. A seat can also name no profile; Prowl then binds it to a local profile at
start, with the rule of a workflow launch role (`docs-ai/063-agent-workflows/dsl-spec.md`). A
Mission keeps a frozen copy of its bundle. The process is text for the lead; Prowl enforces the
structure, the gates, and the limits.

- **A name is not an identity.** A team has three things that must not be one: its ID (the
  name that a person types), its source, and its history. A user bundle gets a generated
  `uid` in `team.yaml` when it is made; the `uid` syncs with the bundle. `team save` returns
  the full identity (the source and the ID), and the Mission saves it. A reopen, the **Save as
  Team** button, and each later start from that Mission use the identity, not the bare ID.
- **A bare ID that two sources have is refused.** A workflow file of a repository wins over a
  user file with the same ID. For a team this rule would start a different team than the one
  that was saved a moment before. Thus `prowl mission start <id>` works when one source has
  the ID; with more than one, it is refused with the list of full names (`user:<id>`,
  `repo:<id>`), and each full name starts its team.
- **A save does not approve a rule.** A protocol text goes into the instructions of each member
  of each later Mission, so it has more authority than a note or a fact. An agent can save a
  team at once when the bundle gets no protocol text and replaces nothing. A save that sets a
  protocol text that is not empty, replaces a team that exists (`--replace`), or removes its
  protocol text becomes an item in Needs You with the difference; Prowl writes the bundle only
  after the approval, and refuses the approval when the target changed after the request (also
  on a different Mac, after a sync). A save by the person in the app is its own approval. The
  instructions of a Mission that runs do not change: it keeps its frozen copy.
- **Save onto a team, or make a new one.** `--replace` keeps the identity of the team and its
  store. A team that was deleted and a new team with the same ID are two teams: the store of
  the first one has no owner (see Memory), and the new team does not get it until the person
  moves it.

The protocol text and the charter of a seat must stay after a context compaction. Claude Code
gets them with `--append-system-prompt-file`. Codex gets them with `-c developer_instructions=…`
(to be verified). Other runtimes get the seat name and a re-read command in each task line.

A profile without a Dedicated Home can hold a seat and has Prowl memory. It has no instructions
or skills of its own, because a runtime loads those from its home. A later slice adds "clone
this profile with a Dedicated Home".

### The person and the position

A coordinator chooses profiles for the seats of an ad hoc team, and a lead chooses them for its
child Missions. The first plan did not say how. Today they see only the name, the runtime, the
model, and the effort. A profile thus gets a **description**: a text of the person that says what
the profile is good for and when to use it. Three texts can now say something about a member. Each
one has one owner and one reader:

| Text | Says | Reader | Where |
| --- | --- | --- | --- |
| Description of a profile | What it is good for, and when to use it | The one who chooses: the person, a coordinator, a lead | The profile. New (B21) |
| Instructions of a profile | How this agent always works | The agent | `CLAUDE.md` or `AGENTS.md` in its Dedicated Home. The runtime loads it, and Prowl adds nothing ([053](../053-agent-profiles/000-plan.md)) |
| Charter of a seat | What the member does in this team | The agent | The team bundle (C2). In an ad hoc team, the brief and the tasks say it |

- **The profile is the person, and the seat is the position.** This does not change. One profile
  can hold a different seat in each team. When its description and the charter of its seat are not
  the same, the charter is right for this team.
- **The description is not an instruction.** Prowl does not give it to the agent that runs with the
  profile, at the launch or in its card. The agent can still read it with `prowl profiles list`, as
  each one who chooses does. A person who writes "never change files" there has not set a limit.
- **Confirmed by onevcat (2026-12-30, question card `f4aa7afb`):** the responsibility in a team
  stays with the seat, and the profile gets only the description. A role that also instructs its
  agent is a later decision. It then needs a field of its own, a rule for a home that has an
  `AGENTS.md` already, and a way for a profile without a Dedicated Home. The description keeps its
  meaning and its format in each case.

### Memory

| Memory | Content | Store | Key |
| --- | --- | --- | --- |
| Personal | How this profile works; what the user prefers | `config/memory/profiles/<profile-uuid>/` | The UUID of the profile |
| Team | Facts: what the team learned about its own cooperation. Records: one for each brief that ended | `config/memory/teams/<team-key>/`; records first in `state/memory/teams/<team-key>/` | The identity of the team (below) |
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
- The team key is the identity of the team: `prowl.*` for a bundled team, `user` and the `uid`
  of the bundle for a user team, or the project ID and the ID for a repository team. A
  repository with no `origin` has no project ID, so the store of its teams is local. Thus
  bundled, user, and repository teams have stores of the same kind, two teams with one ID do
  not share their memory, and a new team with the ID of a deleted one does not get its
  history. An ad hoc Mission has no team store; `team save` makes one and moves the records of
  that Mission into it.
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
  synced. The switch follows the content, not the kind of the store: a team fact or a personal
  fact whose source is a Mission of such a project stays on this Mac too, in the local side of
  its store (`~/.prowl/state/memory/`), and so do its records. Each store thus has a synced
  side and a local side, and the index and the search read both.
- Each line of an index names the source of its fact (profile and date). A fact that an agent
  wrote is information, not an instruction or an approval; the injected text says so.
- **Facts and records.** A fact is what an agent chose to keep. A record is what happened, and
  Prowl writes it; no agent must remember to do so. Thus a Mission teaches its team something
  also when nobody writes a fact.
  - **One record for each brief that ends**: when the parent accepts the `result`, when the
    parent or the person cancels the brief (the record has the reason), or when the Mission
    closes with an open brief (the record then says "closed with no accepted result", so no
    reader takes it for accepted work). A returned result ends nothing: the brief is the same,
    and its record has each submission. An empty brief that never became active leaves no
    record. The record holds the team, the project, the branch, the members with their seats
    and profiles, the brief, each submission of the result with its adjudication (the accept,
    or the return with its reason), the tasks with their counts of returns, the final verdict
    of each gate, the measured facts of the last submission, and the notes of that brief.
    Prowl copies the text into the record, so a record is complete after the files of the
    Mission are gone.
  - **First settled on this Mac.** The event that ends the brief commits, in the same
    transaction, the identity of the record (the ID of the brief, which is unique on all Macs),
    the pointers to its texts, the number of its last note, and the state "to write". Prowl
    then writes the record as one file in the local side of the team store
    (`~/.prowl/state/memory/teams/<team-key>/records/`; for an ad hoc Mission, in the files of
    the Mission). After a restart, Prowl writes each record that is still "to write" from the
    committed data, and a second write gives the same file. The files of the Mission that the
    record needs are protected until then. Thus an accept and its record are one fact: no
    record exists for an accept that failed, and no accept loses its record.
  - **Then published, only where the person allows it.** Records stay on this Mac by default.
    A record is a copy of a brief, of each result, and of the notes; the remote of the config
    repository keeps its history also after a delete; and one token in a note would stop the
    sync of all other config (102 stops a commit on a token pattern), with no way to edit a
    file that Prowl never changes. Each project has a switch "sync the records of this
    project" (off). When it is on, Prowl checks a finished record with the patterns of
    [102](../102-config-sync-command/000-plan.md) and publishes it into
    `config/memory/teams/<team-key>/records/` as one atomic step. A record with a finding stays
    on this Mac and says why. Paths in a record are relative to the worktree. A publish that
    fails does not change the accept; Prowl tries it again. A file with the same ID and
    different content is a conflict that Prowl reports, and it overwrites nothing. The switch
    is for records that come after it: Prowl does not publish older records when the person
    turns it on or saves a team, and it says that the Git history keeps what was published
    when the person turns it off. A project that stays on this Mac (see above) never publishes.
  - Prowl never changes a record after the write, so the rule for two Macs holds for records
    too. The search reads the local side and the synced side and shows a record one time, by
    its ID.
  - **Records are not in the index.** A long index makes each read worse. The index of a team
    store ends with one line: the count of records and the command. `prowl memory search
    --records` and `prowl memory show` read them, and a member looks when its work needs it.
  - A record is information, as a fact is. The output says so.
  - A record has a size limit. The adjudication with its reasons and the gate verdicts are
    kept first; the part with the notes is cut at the limit and says so. Prowl removes no
    record of a saved team by itself. The person sees where the records of each project are,
    stops their sync, and deletes one in Settings.
  - The records of an ad hoc Mission that nobody saved go away when the Mission is archived
    (see Mission lifecycle).
- **The order of the three kinds.** Personal and project memory need no team and no Mission and
  come first. Team memory comes with the saved team, not after the team definitions in depth: a
  team that cannot learn is only a list of profiles.
- **Four names on the card and in the UI**, so that an agent and a person do not mix them: the
  *team rules* (the protocol text: an instruction), the *Mission notes*, the *brief records*,
  and the *facts* (the last three: information).
- A change to a team `protocol.md` or to a repository `AGENTS.md` needs the approval of the
  person. For the protocol text of a user team, `team save` has this approval from its first
  slice (see Teams); it does not wait for the Settings list of memory.
- Tidy ("dreaming") is an explicit bundled workflow, not in the first version.

### Storage

| Data | Location | Synced |
| --- | --- | --- |
| Team definitions | Files, `~/.prowl/config/teams/` | Yes |
| Personal, team, and project memory; the records of a project that syncs them | Files, `~/.prowl/config/memory/` | Yes |
| Missions, members, tasks, items, delivery state, Needs You | SQLite, `~/.prowl/state/coordination.sqlite` | No |
| Briefs, reports, message bodies, notes, gate summaries, frozen bundles, the records of an ad hoc Mission | Files, `~/.prowl/state/missions/<id>/` | No |
| Memory indexes; the records of teams (each one, before and without its publish); memory of a repository with no `origin`; all memory of a project that stays on this Mac | Files, `~/.prowl/state/memory/` | No |

The app is the only writer of the database; the CLI uses the socket. One app process owns the
coordination state of a data folder: it holds a lock, and a second instance on the same folder
(a Debug build next to the release app) warns that dispatch receipts are temporary. It keeps
in-memory dispatch for workflows and disables features that require the store. Only
the owner can mark the work of an earlier process as interrupted. A body is written first, as a
file with a unique name; the rows that point to it are committed after that, so a failed write
publishes nothing and a file with no row can be removed. A record is the one exception: it is
made from data that is committed already, so its rows come first and its file after them (see
Memory). A row holds facts and pointers; text that an agent or a person reads is a file. The index and the state of workflow
runs move into the same database in a separate slice; run content stays in files, and old
runs expire (history keeps three days).

### Surfaces

UI principles: the Mission is the unit of attention and has one row in each surface; all
surfaces show one summary (a roll-up state and one reason line); a surface is quiet while a
Mission runs normally; a drill-down does not leave the view.

- **CLI**: `prowl worktree`, `prowl message`, `prowl inbox`, `prowl task`, `prowl mission`,
  `prowl team`, `prowl memory`. Each line that Prowl types ends with the next command, as
  workflow lines do. The contracts follow `docs-ai/013-prowl-cli/contracts/`.
- **Guidance for agents**: a member gets a short protocol card with the protocol text of its
  team (and its charter, when the seat has one) and needs no skill in its home. The card names
  the commands for notes and memory when they exist. A lead reads `prowl team guide`, which the app prints, so that the guide
  and the commands are one version. The bundled `prowl-team` skill is a short entry for an
  agent that starts Missions. The general `prowl-cli` skill is not given to members: its pane
  commands are outside the channels of a Mission.
- **Mission summary**: roll-up states needs you, problem, running, waiting, completed.
  "Waiting" is new: a member that ended its turn and waits for another party is not Done.
- **Sidebar**: a second page with one flat list of all Missions, the ones that need the person
  first; a worktree row has only a mark. **New Mission** starts a coordinator from one text. See
  [045](045-missions-sidebar-and-coordinator.md). The order of worktrees does not change.
- **Active Agents and Agent Island**: one row for each Mission, not one for each member. The
  counts of the island count rows. Attention cells: items for the person, members on a
  permission prompt, completed Missions.
- **Reminders**: a turn of a member in which the person typed no text produces no Done mark and
  no notification when it ends. When the person submitted text at any time in the turn, also
  after a delivery started it, the turn keeps the behavior of today. A workflow that runs as a
  gate sends no notification of its own: its end and its problems go through the Mission.
- **Agents popover and Command Palette**: start a team, with the admission rules of workflows.
  **Save as Team** on the row of an ad hoc Mission. No new permanent toolbar item.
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
| A team is a lasting place, and a Mission is one piece of work in it | A team is only a definition that each Mission copies (first decision) | Decision of onevcat, 2026-12-21. A team must get better with use, and a definition holds nothing that a Mission learned. |
| Saved teams first; charters for seats, bundled teams, and the editor last | The full team file before the first saved team (first order) | A saved ad hoc team is an entry that the person understands at once, and it needs no template. What a template must hold is known only after real use. Capable agents with a shared place and good commands organize themselves; a fixed process is a guess about them that ages. |
| Notes: text for all members of a Mission, with no delivery | Only channels between two parties; a broadcast to all members | A member saw only its own part of the work. A broadcast wakes each member and mixes their contexts. A note is read on demand. |
| Notes are written in the Mission and kept by the team | One list for the team; notes that end with the Mission | Missions of one team that run at the same time would mix in one list. Notes that end with the Mission teach the team nothing. |
| Prowl writes a record for each brief that ends | Only the facts that agents write | When nobody writes a fact, the Mission teaches nothing. A record needs no model and no memory of an agent. |
| Records are not in the index | One index line for each record | The index must stay short: a long memory makes each read worse. A member searches the records when its work needs it. |
| Team memory comes with the saved team | Team memory as the last slice (first order) | "A team gets better with use" is what this feature must prove, and the first order could not test it before the end. |
| A save by an agent that sets or changes a protocol text needs the approval of the person | The approval comes with the Settings list of memory, in the last release | The joint evaluation of #1256: `team save --protocol` and `--replace` let an agent write instructions for each later member, and the slice with the approval could be dropped. |
| A team has an identity apart from its ID; a bare ID that two sources have is refused | The rule of workflows: the repository file wins | A user team that was saved a moment before would start as the repository team with the same ID, and a new team would get the history of a deleted one. |
| A record is settled on this Mac in the transaction that ends its brief, and published in a second step | Write the record file into the synced folder, then commit | A sync between the two steps showed a different Mac a result that was never accepted, or lost the record of one that was. |
| Records stay on this Mac; each project can sync them | Records sync by default (first decision of #1256) | Decision after the joint evaluation, 2026-12-21. A record is a copy of briefs, results, and notes; the config remote keeps history after a delete; one token in a note stops the sync of all config. Facts, which an agent chose to keep, still sync. |
| A note belongs to the brief that was open when it was written | Each record copies all notes of the Mission | A Mission with ten briefs copied its first note ten times, and the size limit cut the newest notes. |
| The records of an ad hoc Mission go away with its archive | Move them to a store with no team | A store with no owner needs a retention rule and a delete path of its own. `team save` before the archive keeps them, and the reminder names the date. |
| The reviewed version is measured at the verdict, not at the end of the gate | The clean commit at the end of the gate | Review Loop writes a summary after its last review. A commit in that time gave a clean tree that no reviewer read. |
| A profile has a description for the one who chooses; the charter of a seat says what the member does | A role on the profile that is also the instruction of its agent; the `AGENTS.md` of its home as the description | onevcat, 2026-12-30. A profile sits in many teams, so its text cannot say what it does in one of them. The `AGENTS.md` is for the agent, exists only with a Dedicated Home, and can be long. |
| One text field | A short role and a text | The name of the profile is already the short part, such as "Reviewer". Two fields make the person decide where a sentence goes. |
| SQLite for coordination state | JSON files; one JSONL log for each Mission | Claims, deliveries, and receipts change together, and the state must survive a restart. |
| Push from the host, pull by the agent | Polling; a patrol agent | See the research in [proposal.html](proposal.html), section 17. |
| Limits with no approval | Approval for each start | The aim is less work for the person. |

## Open questions

- The behavior of a seat charter after a context compaction in Codex.
- The folder trust behavior of Claude Code and Codex in a new worktree: answered in
  [007](007-a9-folder-trust.md).
- How a workflow role binds to a member of the Mission (for example the reviewer seat) and
  not to a new pane. See slice C3d in [slices.md](slices.md).
- How does each runtime show a turn that ends with an error (a usage limit), and can Prowl
  tell it from a normal end? Answered for Claude Code in
  [022](022-nudges.md#what-each-runtime-shows). Codex showed no such signal, and most other
  runtimes are not measured.
- The exact table schema. The slice that adds the store defines it.
- Do members write and read notes with only the card as their guide? The live run of release 3
  records how often they do, and the card and the guide change from that.
- The size limits of a note and of a record, and how long records stay.
- Does a team learn? The acceptance of release 3 answers it with two new Missions and a control
  run with no team store. If a member reads a record only when it is told to, the card and the
  search change first; if it reads and does nothing different, what a record holds changes.
- Is "records stay on this Mac" the correct default for a person with two Macs? Release 3
  records how often the second Mac needed a record that it did not have.

## Amendments

- 2026-12-30 — [The Missions page and the coordinator](045-missions-sidebar-and-coordinator.md). The sidebar gets a page
  for all Missions, and the rows below the worktrees go away. **New Mission** takes one text, and a coordinator splits it
  into Missions. From the acceptance of release 2 by onevcat.
- 2026-12-30 — [The decision of the person through the lead](042-decision-through-lead.md). The person can accept or
  return a result with a message in the pane of the lead.
- 2026-12-29 — [Reminders inside a Mission](039-mission-reminders.md) (B8). A turn that Prowl started makes no reminder.
  An agent that waits shows Waiting. The Dock counts the items of Needs You and the prompts.
- 2026-12-29 — [The sidebar rows of Missions](036-mission-summary.md#the-sidebar) (B5, part 2). A Mission and an agent
  outside of Missions are rows under their worktree. A setting hides them.
- 2026-12-29 — [Close](035-close-and-reopen.md) (B3a, part 1). `mission close` and **Close Missions…** end a Mission with
  its panes and release its worktree. Only the person can close one that has open work.
- 2026-12-29 — [The Mission summary](036-mission-summary.md) (B5, part 1). `mission status` has the state and the line that
  each surface will show. A task at the return limit is not a problem.
- 2026-12-29 — [Mission pause](038-mission-pause.md) (B4a). The switch for all Missions and the pause of one
  Mission are independent. Only the person can end a pause.
- 2026-12-29 — [B13a](030-b13a-worktree-guard.md) (#1340). An open Mission prevents archive and delete.
  Only the person can close the listed Missions in the app. Cleanup needs a new request.
  The Release switch moves to a separate PR for the person to decide on at K4.
- 2026-12-29 — [Member sessions, part 1](034-member-sessions.md) (#1345, B1c). `mission assign --resume | --new` for a member and
  for the lead. A member that is gone keeps its tasks and gives its place among the six away.
- 2026-12-29 — [Reports and Needs You](032-reports-and-needs-you.md) (B2, #1344). The lead reports progress and questions,
  and the tree of Missions gives the next party. Requests move to B4b.
- 2026-12-29 — [A process that left the process tree](031-mission-boundaries.md#a-process-that-left-the-process-tree).
  The session of a detached caller shows its pane. The member token gives only the limits of a member, because each
  process of the same user can read it.
- 2026-12-29 — [Mission boundaries, part 2](031-mission-boundaries.md#the-member-token) (#1343). A member has a token for
  a caller that the process tree does not show, and a Codex member runs with no shared daemon. The policy covers
  workflow runs, and their panes count for the limit. `mission start` warns about folder trust questions.
- 2026-12-29 — [B1a, part 2](029-b1a-mission-core.md#part-2-ad-hoc-teams) (#1342). Ad hoc teams: `mission start`,
  `assign`, `report --kind result` and `card`. The giver of a task can be the person. The acceptance of a brief
  completes the Mission.
- 2026-12-29 — [A5c follow-up](022-nudges.md#follow-up-a-question-about-the-work-below) (#1337). A question
  about a task also excuses the task that it serves. The return limit counts returns, not submissions.
- 2026-12-29 — [Coordination receipts](033-coordination-receipts.md) (#1336). Distinguish a submission from a
  decision and a buffered hook from current evidence.
- 2026-12-29 — [Mission boundaries](031-mission-boundaries.md) (B1b, #1339). The policy table has the rows for a shell
  pane, a pane that a member made, and the CLI of the person.
- 2026-12-28 — [B1a, part 1](029-b1a-mission-core.md) (#1338). The tables, the states, the limits and the
  registration of Missions, with `mission status` and `mission log`, behind a switch that is off. No command
  starts a Mission yet.
- 2026-12-28 — Release 1 is accepted (G1), and the size estimate is made again from its real cost. See
  [slices.md](slices.md#release-1--building-blocks).
- 2026-12-27 — Drafts in agents whose input box Prowl cannot read (#1333). Prowl estimates a draft from the
  local input, and automatic lines wait in the queue while there is one. The rule and its limits are in the
  [message contract](../013-prowl-cli/contracts/message.md).
- 2026-12-24 — [Agents that stopped at quit](028-stopped-agents-notice.md) (#1326). After a launch, the Active
  Agents panel tells how many agents stopped with the last quit. Since 2026-12-27 a person can resume them there.
- 2026-12-24 — [Startup prompts, part 2](025-resume-startup-prompt.md#part-2-a-resume-that-timed-out-keeps-its-pane) (#1325).
  After the timeout, a resume keeps its pane until the agent of the record reports its session there, the
  pane closes, or the agent exits. The next call waits for the same pane.
- 2026-12-24 — [Startup prompts, part 1](025-resume-startup-prompt.md) (#1322). A Codex resume does not check
  for updates, because the update prompt holds the session back.
- 2026-12-24 — [Recovery counts](027-recovery-counts.md) (#1327). Show the work an agent gave and holds.
  List verified stopped processes separately from live targets.
- 2026-12-24 — [Interrupted tasks in the recovery digest](026-interrupted-tasks.md) (#1324). Tell a
  returning giver which assignments stopped, even if it did not request notifications.
- 2026-12-24 — [Suspended agents](024-suspended-agent.md) (#1319). Keep a verified process across
  either order of the hook and roster reports. Refuse a second launch until it exits.
- 2026-12-24 — [A6b, part 2](023-agent-redelivery.md#part-2-when-to-offer-a-digest-1315) (#1315). Give a recovered
  agent one input with the work still due. Renew assignments on a confirmed change of session
  in the same pane. Wait for layout restoration before opening a resumed tab.
- 2026-12-23 — [A6b, part 1](023-agent-redelivery.md) (#1314). Recover the giver's authority, task
  pointers and unread wake items in the confirmed agent's new pane.

- 2026-12-23 — [A5c, part 2](022-nudges.md#part-2-nudges-and-excused-obligations-1310) (#1310). Nudge an
  agent about each held task and each submission that is not excused, then tell the party above. Only
  tasks with `--notify` have this rule.
- 2026-12-23 — [A5c, part 1](022-nudges.md) (#1307). Count the end of each turn once. For Claude
  Code only the hook counts, so a background job no longer delays a question reminder. The hook is also
  accepted after the agent changes its directory.
- 2026-12-23 — [Review evidence](021-review-evidence.md) (#1304). When both Git facts are known, show
  them in the submission notice and ask the giver to decide after verification.
- 2026-12-22 — [T3, part 2](018-t3-recorder.md#part-2-live-run-and-reduced-scenario) (#1297). `two-workers` is a reduced recording of a
  live run with Claude Code and Codex. The lead read both answers and accepted neither.
- 2026-12-22 — [T3, part 1](018-t3-recorder.md) (#1292). `prowl events export` returns the event log. Commands
  and answers are recorded only in the private Debug copies of the acceptance runner.
- 2026-12-22 — [Submission notices](020-submission-notices.md) (#1299). Give the sender of a task
  versioned review commands and log the outcome of each Git sample.
- 2026-12-22 — [A5b, part 2](019-questions.md) (#1301). Forward a question along the delegation chain.
  Pause the original until the child outcome arrives. Require a reminder before no answer.

- 2026-12-22 — [A5b, part 1](019-questions.md) (#1293). Track questions separately from inbox
  reads. Route answers by agent ID and withdraw questions with their task.

- 2026-12-22 — [A5a, part 3](017-inbox.md) (#1289). A giver can request a notice for each submission.
  A move tells the former holder to stop. Acceptance waits for the next pointer.
- 2026-12-22 — [A5a, part 2](017-inbox.md) (#1287). Send message pointers to agents with inboxes,
  retain inline delivery for other agents and quote terminal controls on text reads.

- 2026-12-22 — [A5a, part 1](017-inbox.md) (#1281). Store inbox items by agent ID and read them
  from the receiving pane.

- 2026-12-22 — [A7, workflow run index](016-workflow-run-index.md) (#1277). The store owns the
  index and the state of workflow runs; `run.json` keeps only the content. Runs of an earlier
  version are not in Workflow History and expire on the disk.

- 2026-12-22 — [A4c, part 2](015-task-adjudication.md) (#1278). Move a task to a live agent with the
  same ID, expose delivery status on reassignment and name a parent task with `--serves`.
- 2026-12-22 — [A4c, part 1](015-task-adjudication.md) (#1275). Versioned answers carry measured Git
  facts. The giver can accept, return and cancel. Move and `--serves` follow in part 2 before K2.

- 2026-12-22 — [A8, bundled skills in Dedicated Homes](014-a8-profile-skills.md) (#1274).
  `prowl skills` also links into the homes of Claude Code and Codex profiles; a synced skills
  folder keeps the link out of Git with an exact `.git/info/exclude` line.

- 2026-12-22 — [A4b, addressed tasks](012-addressed-tasks.md) (#1272). Multiple assignments can share a
  pane. The worker names the task and assignment in every answer. Existing agents receive a
  pointer immediately or after protected input clears. #1268 added the shared scenario harness.

- 2026-12-22 — [A1c, worktree list](013-worktree-list.md) (#1267). The list reads only the
  loaded state; a change outside Prowl shows after the next load, and `--refresh` waits for a
  load generation in the reducer.

- 2026-12-22 — [A6a spike 2, resume after a quit](011-a6a-agent-resume.md) (#1269). Claude Code and
  Codex resume their native sessions after a quit of the app; the resume commands differ in shape.

- 2026-12-22 — [A4a, workflow step receipts](010-workflow-step-receipts.md) (#1264). A workflow step
  and an ordinary dispatch can stay open independently on the same pane.

- 2026-12-22 — [T2, coordination scenarios](009-coordination-harness.md) (#1262). The harness
  and stubs replay the same dispatch traces and restart after each write.
- 2026-12-21 — [A2, messages to a working agent](008-a2-agent-messages.md) (#1260). A held line
  is dropped on pane close, agent exit and restart; `queued` has no receipt until A5a.

- 2026-12-21 — [A3, coordination store and event log](006-coordination-store.md) (#1257). A second
  instance retains in-memory dispatch so existing workflows still run.
- 2026-12-21 — [A9, folder trust option for profiles](007-a9-folder-trust.md) (#1258). Only Pi has a
  mapping; the launch folder must be the target Git worktree or inside it, so a plain folder
  project is not trusted yet.

- Updated 2026-12-21: the joint evaluation of #1256 (two reviewers, one report). It kept the
  five releases and the three choices of the amendment below, and changed these rules: a save
  by an agent that sets or changes a protocol text needs the approval of the person; a team
  has an identity apart from its ID, and a bare ID that two sources have is refused; a record
  is settled on this Mac with the event that ends its brief and is published in a second step;
  records stay on this Mac unless a project syncs them; a note belongs to the brief that was
  open when it was written; the reviewed version of a gate is measured at the verdict; no
  agent gets a command for a forced close, also not for a short time. D11 became D11a and
  D11b, and release 3 is accepted with two new Missions and a control run — see
  [slices.md](slices.md).
- Updated 2026-12-21: a team is a lasting place and a Mission is one piece of work in it
  (channel and thread). New: notes (text for all members of a Mission, with no delivery), records (Prowl
  writes one for each brief that ends, into the store of the team), and saved teams as the main
  form of a team. Team memory moved from the last slice to the saved team. The delivery plan has
  five releases: "Teams that learn" is release 3, and the team definitions in depth are release
  5, with a scope that is decided again after real use (#1256) — see [slices.md](slices.md).
- Updated 2026-12-20: T1 adds the Debug stub and the acceptance runner — see
  [003-stub-acceptance.md](003-stub-acceptance.md).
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
- Updated 2026-12-29: C3b maps Review Loop verdicts for ad hoc teams. See [041-gate-verdicts.md](041-gate-verdicts.md).
- Updated 2026-12-29: C3a records and runs submit gates. See [040-gate-attempts.md](040-gate-attempts.md).
- Updated 2026-12-30: Store close reasons and prepare paged history and reopening for the Missions sidebar. See [043](043-recently-closed-missions.md).
- Updated 2026-12-30: Track work and human input separately before an automatic close. See
  [044](044-mission-activity.md).
- Updated 2026-12-30: Count idle time separately from the day when the row can offer a quiet
  close notice. See [046](046-mission-close-timers.md).
- Updated 2026-12-30: Link only results waiting directly for a person to a unique open PR or MR.
  A supervisor still decides on its own results. See [047](047-mission-report-pull-request.md).
- Updated 2026-12-30: A verified merge can settle a result waiting directly for the person. Supervisors
  still decide their own briefs. See [048](048-mission-close-after-merge.md).
- Updated 2026-12-30: Recheck idle Missions after the notice period. Keep local work and retry the next day.
  See [046](046-mission-close-timers.md).
- Updated 2026-12-30: Check local work before expiry and recheck a blocked merge after close. See
  [049](049-automatic-worktree-cleanup.md).
- Updated 2026-12-30: The reminder of a result ends after 24 hours of Prowl. The result stays open in the bell and on
  the Missions page. See [050](050-old-results.md).
- Updated 2026-12-30: One button ends a Mission with only a finished result and continues the archive or the delete. See
  [050](050-old-results.md).
- Updated 2026-12-30: A profile gets a description, so that a coordinator or a lead can choose a member by it. The
  seat keeps the responsibility in a team. See [The person and the position](#the-person-and-the-position) and slice
  B21 in [slices.md](slices.md).
- Updated 2027-01-02: Keep the history of a coordinator across retries and changes of parent. See
  [052](052-coordinator-history.md).
- Updated 2027-01-02: Read a coordinator's history with `prowl mission timeline`. Keep the first brief with
  the registration even if the launch fails. Record later briefs on the task binding, including when
  the Mission stays running after cancellation. Show who cancelled the brief and which task ended.
  See [052](052-coordinator-history.md).
