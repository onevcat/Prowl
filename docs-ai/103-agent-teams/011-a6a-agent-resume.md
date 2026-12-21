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
- **Gone.** A pane that closes makes its record `gone` (`pane-closed`). The launch identity of
  the pane ends with its agent (docs-ai 053): when Prowl retires it while the pane stays, the
  record is `gone` (`agent-exit`). A shell without `COMMAND_FINISHED` can show the next agent
  before the entry is released; a new local launch root ends the record the same way (an engine
  replaced under a live launcher keeps it). When the store opens, each `live` record becomes `gone`
  (`restart`), like `interruptPending`. A gone record is final; a later agent in the same pane
  has no record.
- **Owner only.** A second instance has no store: it keeps no record, `agent_id` is `null`,
  and `--gone` returns `AGENTS_FAILED`.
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
  dispatch. PR 2 must not resume a record whose `last_pane` is live again.
- An agent that ends before the detector first sees it keeps its record `live` until its
  pane closes or Prowl starts again.
