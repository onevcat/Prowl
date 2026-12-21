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

### Left by the spike

- Claude Code: `~/.claude/projects/-private-tmp-a6sga71bfim-repo/8d1f6936-56dc-4f4f-b312-d089437fb531.jsonl`
  and a trust entry for `/private/tmp/a6sga71bfim/repo` in `~/.claude.json`.
- Codex: `~/.codex/sessions/2026/12/22/rollout-2026-12-22T03-58-42-01a299f8-6378-75c2-aa94-0035a2b4704e.jsonl`
  and trust entries for `/private/tmp/a6shyy8xnqw/repo` and `/private/tmp/a6s4t8jixxg/repo` in
  `~/.codex/config.toml` (the first is from a run that stopped on the notice of finding 5).
- Nothing was deleted.
