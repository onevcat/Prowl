# 103.022 — A5c, nudges and excused obligations

A5c has two parts. Part 1 finds the end of a turn and applies it to the question
reminder of [019](019-questions.md). Part 2 adds the obligations of tasks and
submissions, their excuses, and the notice to the party above.

## Part 1. The end of a turn (#1307)

Prowl had one source for the end of a turn: the pane goes from `working` to
`done` or `idle`. The hook of the runtime went only to `agents wait` and the
workflows. `AgentTurnTracker` now reads both for each pane and counts each turn
one time.

The display decides. It is late, but it also waits for a prompt that the runtime
queued behind the turn. It cannot decide while a background job runs, because
Claude Code then shows `working` between its turns. Only in this case does the
hook count: `Stop` lists the job in `background_tasks`.

| Order | Result |
| --- | --- |
| Hook without a job, then display | The display counts |
| Display, then hook | The display counts |
| Hook with a job, then display | Both count. The job ended, usually with one more turn that reports its result |
| The same session and turn ID again | Does not count |
| Hook with a job while the composer has a draft | The display decides when it settles |

**Lines in the queue of the runtime.** Claude Code can keep a line that arrives
during a turn. If the turn uses no more tools, it ends before the agent sees the
line: `Stop` came 0.75 s before the answer to the queued line, with no `done`
between them. Thus the hook of a turn does not count while an item that Prowl
typed during that turn is unread. The next end counts.

**The second count behind a job.** Claude Code usually starts one more turn when the
job ends, but a person can also stop the job. The display does not show the
difference, so both count. This is safe for a question: a second step needs a
reminder that arrived, and a reminder that arrives starts a turn of its own. The
display then stays `working` until that turn ends.

A hook that waited for the session of its pane does not count. Codex uses this
wait also for its temporary threads, for example the one that makes a title. The
display already counted the turn, and a newer turn can run when the wait ends.

A turn ends in one of three ways. Only `finished` moves a question. `interrupted`
means that a person stopped the turn or has a draft in the composer. `failed`
means that the runtime stopped it with an error.

**Behavior fix.** In A5b, a background shell of Claude Code delayed the question
reminder until the shell ended. The reminder now follows the `Stop` hook. The
`questions` scenario ends one turn in this way.

### What each runtime shows

Measured on 2026-12-23 with Claude Code 2.1.357 (`claude-haiku-5-5`) and Codex
0.179.0 (`gpt-6-luna`). The other rows come from the decoder and its fixtures.

| Runtime | Turn ID in the hook | End with an error | Background work |
| --- | --- | --- | --- |
| Claude Code | `prompt_id` | `StopFailure`, and OSC `error` | The root status stays `working`, a child status names the job, and `Stop` lists it in `background_tasks` |
| Codex | `turn-id`, not used | Not seen | Not reported. The status is `done` while a background terminal runs |
| Qoder | Not known | `StopFailure` | Not known |
| Other runtimes with a hook | Not known | Not known | Not known |
| Runtimes with no hook | None. The display is the only source | OSC `error`, if they report it | Not known |

When the background job of Claude Code ends, Claude Code starts a new turn with
a new `prompt_id`. `agents wait --until idle` also waits for that job. This is
the idle veto of [064](../064-agent-completion-signals/000-plan.md) and does not
change here.

### Limits

- The tracker is in memory. After a restart of the app, a turn counts when its
  end arrives after the start.
- A runtime that keeps `working` for a background job and does not list the job
  in its hook, for example Oh My Pi, counts when the job ends, as before.
- A hook with a job can arrive after the display settled and the next turn started.
  This needs a job that ends in the short time between the two signals. The hook
  then counts for the next turn, unless an item of that turn is unread.
- While a job runs, Prowl sees no start of a turn. A line that arrives during such
  a turn can count at its end, before the agent saw the line.
