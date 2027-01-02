# 103.011 — A6a: Durable agent identity and resume

## Context

[A6a](slices.md#a6a--durable-agent-identity-and-resume) gives each agent that Prowl starts from
a Profile a record that outlives its pane and the app, and `prowl agents resume` starts it again
in its native session. The slice asks for a second small spike first: the first spike
([002](002-protocol-spike.md)) did not test a resume after a quit of the app, and it did not run
a Codex member. This entry starts with that spike. The two PRs of the slice add their parts
below.

## Spike 2: resume after a quit of the app

Run on 2026-12-22 on the mini, with a Debug build of `main` in a private bundle (the
`private_bundle` of the acceptance runner) and a throwaway Git repository in `/tmp`. The agents
used the real login of the person and the cheapest models: Claude Code 2.1.353 with
`claude-haiku-5-5`, Codex 0.179.0 with `gpt-6-luna`.

The stand-in script of 002 was not kept, so a new one replaced it. It is outside the repository,
like the first one. For each runtime it:

1. adds a Profile with the model, opens a tab with it, and answers the trust prompt of the new
   folder;
2. sends "Remember this word for later: tangerine. Reply with only the word OK.";
3. reads the session of the pane from `prowl agents`, quits the app normally, starts it again,
   and waits for the layout restore;
4. opens a plain tab in the same worktree and types the resume command of the runtime;
5. asks "What word did I ask you to remember? Reply with only that word."

### Findings

1. **Both runtimes resume after a quit.** The resumed Claude Code and the resumed Codex answered
   `tangerine`. No agent survives the quit: after the start, `prowl agents` is empty.
2. **The resume commands differ in shape.** Claude Code takes a flag:
   `claude --model claude-haiku-5-5 --resume <id>`. Codex takes a subcommand, and its options
   follow the subcommand: `codex resume -m gpt-6-luna <id>`. The resume intent of the adapter
   must therefore place the Profile options per runtime, not append one flag.
3. **The session ID is known early, and it does not change.** `prowl agents` reported it with
   `exact` confidence: for Claude Code from the process log, for Codex from the open rollout
   file. In this run, Prowl identified the Codex session while the first turn was in progress.
   The `turn-ended` hook of Codex later reported the same ID as its `thread-id`. The resumed
   process kept the ID of the old session. The spike did not test a resume before the end of
   the first turn.
4. **A resume in the same folder asks no trust question.** The first start in the new folder
   asked once per runtime, and the answer was saved in the record of the runtime
   (`~/.claude.json`, `~/.codex/config.toml`). The resume in the same path did not ask again.
5. **The runtime can update itself or show a notice at start.** Codex updated itself from
   0.177.3 to 0.179.0 at the first start, printed "Please restart Codex", and exited; after the
   update it showed a one-time announcement over the composer. A resume must not take the
   first idle screen as proof that the agent runs.
6. **A dispatch does not need the environment to complete.** The CLI sends `PROWL_DISPATCH_ID`
   only as diagnostics (`CLI/Sources/prowl/Commands/AgentsDispatchCommand.swift`); the app
   finds the live record by the binding of the calling pane. A6a must therefore make the
   interrupted dispatch pending again and bind it to the new pane. The `resume` scenario will
   verify that the resumed agent can then complete it.

### Consequences for the slice

- The record saves the session ID when the detector or the hook first reports it with `exact`
  confidence, and `agents resume` refuses a record without one.
- The adapters build the resume command per runtime (finding 2). The stub accepts
  `--resume <id>` and keeps that ID.
- `agents resume` returns when the new pane hosts the agent of the record, not when the pane
  is first idle (finding 5).

## PR 1: durable agent records

PR 1 ([#1273](https://github.com/onevcat/Prowl/pull/1273)) adds the records and shows
them. It changes no behavior: a close still settles a dispatch `gone` as before, and no
command resumes an agent.

- **Store.** Version 3 of the coordination store adds the `agents` table: `id` (the Prowl
  agent ID), `created`, `changed`, `state` (`live` or `gone`), `detail` (why gone:
  `pane-closed`, `agent-exit`, `restart`), and a JSON `body` with `profile_id`, `runtime`,
  `session_id` (absent until known), `worktree` (`id`, `path`, `root`, `branch`), and
  `last_pane`. The migration goes from version 0, 1, or 2 to 3.
- **Events.** One row in `events` for each change: `agent.started` with the caller as the
  actor (`app`, `pane:`, or `cli:`, as for `dispatch.bound`), `agent.session` with `app`, and
  `agent.gone` with `app.pane-closed`, `app.agent-gone`, or `app.restart`.
- **Start.** `WorktreeTerminalManager.launchPreparedAgentProfile` makes the record when the
  pane exists. Every Profile launch goes through it: the Agents menu and the palette,
  `create tab|pane --profile`, and workflow steps. A plain shell where the person types an
  agent gets no record.
- **Session.** The record saves the session ID when the detector reports it with `exact`
  confidence for the runtime of the Profile, or when a managed hook of the launch reports it.
  A later ID that differs replaces it and writes another `agent.session`. A non-exact ID is
  never saved. After a hook has reported a session, the detector no longer changes the ID:
  the hook belongs to the launch, and a detector that lags a new conversation would move the
  ID back.
- **Locked store.** The [write queue](006-coordination-store.md) keeps the original launch,
  exact session changes and retirement in order, including their timestamps. Only a committed
  start can publish an ID or locate an inbox, and only for the same launch. Closing immediately
  removes the live identity. A resume must wait for the session and retirement writes to commit.
  If Prowl quits first, a missing start leaves no record, a missing session change leaves the
  previous value, and a missing retirement becomes `restart` on the next open.
- **Gone.** A pane that closes makes its record `gone` (`pane-closed`). The launch identity of
  the pane ends with its agent (docs-ai 053): when Prowl retires it while the pane stays, the
  record is `gone` (`agent-exit`). A shell without `COMMAND_FINISHED` can show the next agent
  before the entry is released; a new local launch root ends the record the same way (an engine
  replaced under a live launcher keeps it). When the store opens, each `live` record becomes `gone`
  (`restart`), like `interruptPending`. A gone record is final; a later agent in the same pane
  has no record.
- **Owner only.** If another instance owns the store or opening it fails, Prowl keeps no
  agent records. Live agents have a null `agent_id`. Both `agents --gone` and `agents resume`
  report unavailable storage with `AGENTS_FAILED`.
- **CLI.** Each row of `prowl agents` has `agent_id`, or `null`. `prowl agents --gone` is a
  flag of the same command and schema version; its data is `count` and `gone[]`, newest
  first ([contract](../013-prowl-cli/contracts/agents.md#gone-records)).

Not in PR 1: `prowl agents resume`, the resume intent of the adapters, a dispatch that becomes
`interrupted` instead of `gone` at a close, and the `resume` scenario. These are PR 2.

### Verification

`AgentRecordTests` covers the record of a Profile launch and none for a plain tab, the session
rules, the close, the end of the agent, the restart, the order of `--gone`, and a second
instance. `CoordinationStoreTests` checks the migration from version 1 and from version 2.
`CLIAgentsCommandHandlerTests` checks `agent_id` and `--gone`. The CLI tests check the flag,
the wire model, the text output, and the schema. The acceptance runner checks that each stub
pane has a record and that a restart ends them all; its event order leaves out `agent.*`.

### Open items

- Gone records grow without a limit. Retention is not decided.
- An undone close brings back a pane whose record is already `gone` (`pane-closed`), like its
  dispatch. PR 2 refuses a resume while that pane hosts an agent (`pane-live`). Since 2027-01-02 the undo
  makes the record live again, except for a member of a Mission: see
  [069.003](../069-undo-close-terminal/003-agent-record-after-undo.md).
- An agent that ends before the detector first sees it keeps its record `live` until its
  pane closes or Prowl starts again. PR 2 ends such a record when it is resumed.

## PR 2: resume

PR 2 adds `prowl agents resume <agent-id>` and makes an interrupted dispatch pending again
when its agent comes back. The store keeps version 3: a resume changes the `state` and `body`
of existing rows and writes two new events.

- **Command.** `prowl agents resume <agent-id>` opens a background tab in the worktree of the
  record and starts the Profile with its **current** settings and the resume form of its
  runtime: `--resume <id>` for Claude Code, the `codex resume` subcommand (options after it)
  for Codex, `--resume <id>` for the stub. It returns when the new pane hosts the agent of the
  record, not when the pane is first idle (finding 5). The record keeps its agent ID, becomes
  `live` with the new `last_pane`, and writes `agent.resumed` with the caller as the actor. The
  result says that the current Profile settings were used.
- **Refusals.** An unknown ID is `AGENT_NOT_FOUND`. A runtime without a resume form (Pi and
  others) is `AGENT_RESUME_UNSUPPORTED`. Every other refusal is `AGENT_RESUME_REFUSED` with
  `details.reason`:
  - `session-unknown`: Prowl never had the session with `exact` confidence;
  - `live`: the agent of the record still runs. The old process can outlive its pane for a
    few seconds (Codex shuts down gracefully after a close, and a second `codex resume` on the
    session waits for the first one to close). Prowl keeps, in memory, the last local processes
    (pid and start time) of each retired record, and the resume waits for them to exit before it
    opens the new tab, within the same `--timeout`; a process that still runs at the end is `live`.
    The same wait covers the dispatches that the agent lost: they settle 300 ms after a close or an
    exit, and only a settled one can move. After the wait, the resume checks the last pane, the
    Profile, and the worktree again and starts the Profile as it is then;
  - `pane-live`: `last_pane` exists again (an undone close) **and hosts an agent**. A
    `last_pane` with only a shell does not refuse: the agent crashed or exited, which is the
    usual case for a resume, and the resume opens a new tab as always;
  - `resuming`: another call resumes the same agent ID now. The second call opens no pane;
  - `profile-deleted`, and `runtime-changed` when the Profile now runs another runtime (the
    session does not exist there). A changed model or argument does not refuse;
  - `worktree-missing`: the worktree is gone, archiving, or deleting;
  - `worktree-changed`: the path now holds a worktree with another ID, root, or branch.
- **A live record without an agent.** A record that is `live` while its pane has no agent (the
  agent ended before the detector first saw it) ends as `gone` (`agent-exit`) first, and the
  resume goes on.
- **Failure.** When the new pane does not host the agent of the record in time, or the agent
  starts and exits (a missing session file, a runtime that updated itself and quit), the
  command fails with `AGENT_RESUME_FAILED`. Its details have the new pane ID and the cause.
  The record stays `gone`, its dispatches stay `interrupted`, and the pane stays open so that
  the caller can `prowl read` it. Prowl does not try again. An agent that ends after its session
  report but before the command returns fails the same way. After a timeout, Prowl still waits for
  the agent in that pane ([025](025-resume-startup-prompt.md#part-2-a-resume-that-timed-out-keeps-its-pane)).
- **Store failure during the move.** When the new pane hosts the agent but the store does not take
  the move of a dispatch, the command tries the ones that are still interrupted two more times. If
  that fails too, it returns `AGENT_RESUME_FAILED` with the cause `dispatches-not-moved` and their
  IDs: the record is live, so a second resume cannot move them, and the caller gives the work again.
- **Close and exit.** When a pane whose agent has a record closes, or that agent exits, its
  dispatches become `interrupted` (actors `app.pane-closed`, `app.agent-gone`) if the runtime
  can resume and the session is known. Otherwise they become `gone`, as in A3. The restart
  rule of A3 does not change. The exit is the end of the Profile launch identity
  (`onLaunchedAgentEnded`), with or without a `session-end`: before PR 2, a delivered dispatch
  whose agent exited without one stayed pending. Both use the 300 ms window of a close, and
  a completion in the window wins. The settlement reads the record when the window ends, so
  a hook session that the record writes when it ends counts. Without a resume form or a
  session, the end of a launch settles the dispatch `gone` (`session_end`, actor
  `app.agent-gone`, as for the dropped pointer of A4b). A matching `session-end` follows the
  same rule: it interrupts the dispatch of a resumable agent (`app.agent-gone`) and settles the
  others `gone` as in A3. When the launch ends after the `session-end`, a new process in the pane no
  longer cancels that settlement. Two cases stay `gone`: a workflow step (it is never resumed, and its
  run reacts to `gone`), and a queued pointer that the agent never got (A4b; the end of a
  launch now drops the held lines of the pane, as an agent removal does).
- **Dispatch ownership.** When a dispatch binds to a pane with a live record, the binding JSON
  saves `agent_id` next to the optional task field of A4b. A resume makes pending again only the
  plain dispatches whose `agent_id` is the agent of the record: state machine event `resume`,
  `interrupted` to `pending`, the binding moves to the new pane, event `dispatch.resumed`. A
  dispatch that a later agent in the same pane got is not taken over. A workflow step stays
  `interrupted`. A binding from before PR 2 has no `agent_id` and is never resumed. No
  environment variable carries the dispatch ID: the resumed agent completes it from the new
  pane through the binding.
- **Rebinding.** The resume applies when the new pane hosts the agent, not when the call
  starts: it reads the interrupted dispatches of the record then, and the machine checks each
  one again, so a dispatch that was abandoned, settled, or moved meanwhile stays. The new
  binding has the surface, target, and current evidence epoch of the new pane. A task is copied
  whole (giver, body, events, and the submissions, return reasons, and giver agent of A4c) and
  only gets the next assignment, assigned at the time of the move, so an answer to the old one
  gets `TASK_STALE_ASSIGNMENT`, evidence from before the move does not count, and the giver can
  still accept or return the next answer. Submission numbers count answers, so a resume adds an
  assignment and no submission. One store call does the move (`AgentDispatchStore.rebind`).
  `task move` of A4c is a decision of the giver and has its own path; its new binding names the
  agent of the new holder, so only that agent takes the task back at a resume, with its `serves`
  parent. The resumed agent gets no new
  pointer: the caller continues it with `prowl message`.
- **Finding the ID.** The details of `DISPATCH_INTERRUPTED` give the cause (`app.restart`,
  `app.pane-closed`, `app.agent-gone`) and the `agent_id` of the binding.
- **Hook session retry.** A hook session whose write failed stays pending and is written at
  the next report or when the record ends, so a failed write does not leave the older session
  as the latest one.
- **Guidance.** The contracts, the manual, and the skill add `agents resume` to the recipe for
  `DISPATCH_INTERRUPTED`, and `prowl message` to continue after it. A dispatch interrupted by a
  closed pane needs the person's confirmation before a resume; Prowl never resumes by itself.

Follow-up: an agent without a record (typed into a shell) still leaves a delivered dispatch
pending when it exits without a `session-end`, until its pane closes or Prowl starts again.
Only the end of a Profile launch settles a dispatch.

Follow-up: a returned task whose new pointer still waits. The agent had assignment 1 and answered,
the giver ran `task return` (A4c), and the pointer of assignment 2 waits in the held queue (the
input of the pane is busy or protected). When the launch ends, the queue drops that pointer and the
task becomes `gone` (actor `app.agent-gone`, as for a dropped pointer in A4b), not `interrupted`. A
resume brings the agent back without the task; the giver sees `gone` and can dispatch again. This
stays: an `interrupted` result would need the resume to deliver the undelivered return pointer
again, which is new behavior (`AgentRecordTests`, the test of a held return pointer).

Follow-up for A6b: a resume moves the open dispatches to the new pane with a new assignment, but
Prowl sends the agent no new pointer. The agent still holds the old assignment number, learns the
new one only from `TASK_STALE_ASSIGNMENT` or `task read`, and does not continue until someone
prompts it. A6b delivers this with the items and the digest. The answer of `agents resume` should
then also name the dispatches that came back (IDs or a count), so that the caller needs no second
query.

Not in PR 2: an automatic resume after a restart (the Resume of a Mission), the resume of a
workflow step, starting agents again when a layout is restored, refusing a resume for a
Mission member (B1a), and A6b. The retention of gone records stays open; a resume adds no
rows. The config root of the old Profile in the poll that sees a successor (PR 1 review) is
existing behavior and stays: the record has already ended when that poll publishes.

### Verification

A `resume` scenario with `close` and `resume` operations and a `resumed` event, in the Swift
harness and with real panes and the stub, with its quit variants. Unit tests for the arguments
of the adapters, the state machine, each refusal, a Profile whose model changed, the owner of
a dispatch (Profile A with X exits, B started by hand in the same pane gets Y, Prowl restarts:
resuming A resumes X only), two concurrent resumes, and the hook retry with an injected write
failure. On the final code, one real resume each of Claude Code and Codex on the cheapest
models.

The real resume ran on 2026-12-22 on the mini, in a private bundle with the login of the person:
Claude Code 2.1.354 with `claude-haiku-5-5`, Codex 0.179.0 with `gpt-6-luna`. Each agent learned a
word in its first turn. The script closed its pane, called `prowl agents resume` one second later,
and asked for the word; then it restarted the app, resumed the agent again, and asked once more.
Both runtimes gave the word both times, with the same agent ID and session ID and without a trust
question. After the close, the resume took 5.2 s for Claude Code and 6.8 s for Codex; after the
restart, 0.7 s and 2.3 s.

The first run of this check found the wait for the old process: Codex still ran for four to five
seconds after the close, and the new `codex resume` stopped at "This conversation is open in another app".
