# 103.022 — A5c, nudges and excused obligations

A5c has two parts. Part 1 finds the end of a turn and applies it to the question
reminder of [019](019-questions.md). Part 2 adds the obligations of tasks and
submissions, their excuses, and the notice to the party above.

## Part 1. The end of a turn (#1307)

Prowl had one source for the end of a turn: the pane goes from `working` to
`done` or `idle`. This is wrong for Claude Code while a background job runs,
because the pane then shows `working` between its turns. The hook of the runtime
went only to `agents wait` and the workflows.

Each pane now has one source. `AgentTurnTracker` keeps its state.

| Runtime | Source |
| --- | --- |
| Claude Code, after its hook reported the session | The hook: `Stop` or `StopFailure` with a new `prompt_id` |
| All others | The display: the pane rests after it worked |

The first version used both sources for one pane. It had an error at each point
where one source took over from the other: a late hook, an old hook again, or a job
that a person stopped. Live runs then showed that the hook of Claude Code is
sufficient. `Stop` comes for each turn that ends, also when the composer has a
draft, and it does not come when a person stops the turn with Escape.

### Signals and invariants

The tracker gets four signals: the display shows work, the display settles, a hook with a
turn ID and the start time of its process, and the arrival of an item. For a pane with a
hook, these rules are always true:

1. A turn ID of a session counts at most one time. The order, a repetition and the
   earlier result do not change this.
2. The end of a background job is not the end of a turn.
3. The end of a turn does not count for an unread item that arrived during that turn,
   because the runtime can keep the item for the next turn. The end of the next turn
   counts. Other items do not wait.
4. There are never more counts than ended turns. Each turn with a hook counts.

If the signals do not show the correct answer, Prowl counts for an item one turn too late
and not one turn too early. A late count makes a reminder late. An early count can close a
question as `no_answer`, and nothing can correct that.

Rule 3 uses two facts:

- **The display shows work when an item arrives.** The next hook ends that turn, so it does
  not count for the item. This is the only use of the display for a pane with a hook.
- **The start time of the hook process.** Claude Code starts the hook after a turn, and
  starts nothing else until the hook ends. Thus a hook that started before an item arrived
  belongs to an earlier turn. It does not count for the item, and the item still waits for
  the hook of its own turn. The time when Prowl gets the hook is not important.

Both times come from the wall clock of the Mac: the kernel gives the start time of the
process in microseconds, and Prowl takes the time of the item after it pressed Enter. If the
times are equal, the item arrived after the hook started, so the count is late.

`AgentTurnTrackerTests` makes all orders of up to three turns: turns that follow each other
with no change of the display, Escape, hooks that reach Prowl at any later time, repeated
hooks, equal times, and one item at each position. It checks the rules for each order with
no exception.

A turn ends in one of three ways. Only `finished` moves a question. `interrupted`
means that a person stopped the turn, or that the composer of a pane without a hook has
a draft. `failed` means that the runtime stopped the turn with an error.

### Behavior fixes

- In A5b, a background shell of Claude Code delayed the question reminder until the
  shell ended. The reminder now follows the `Stop` hook. The `questions` scenario ends
  one turn in this way. Its next turn does not count, because the reminder arrived while the
  display showed work and the agent did not read it. The turn after that one counts.
- Prowl refused each hook from a directory that was not the launch directory. Claude
  Code reports the directory of its shell, so after a `cd` all its `Stop` hooks were
  lost, and `agents wait` did not see the end of the turn. The end of a turn in the
  verified session of Claude Code is now accepted from each directory. The token, the
  process and the session must still match. A new or resumed session must still start in
  the launch directory (`/clear` goes back to it), and other runtimes do not change. The
  rule comes from the internal threads of Codex
  ([064.006](../064-agent-completion-signals/006-s3-wave1-plan.md)).

### What each runtime shows

Measured on 2026-12-23 with Claude Code 2.1.357 (`claude-haiku-5-5`) and Codex
0.179.0 (`gpt-6-luna`). The other rows come from the decoder and its fixtures.

| Runtime | Turn ID in the hook | End with an error | Background work |
| --- | --- | --- | --- |
| Claude Code | `prompt_id` | `StopFailure`, and OSC `error` | The root status stays `working`, a child status names the job, and `Stop` lists it in `background_tasks` |
| Codex | `turn-id`, not used | Not seen | Not reported. The status is `done` while a background terminal runs |
| Qoder | Not measured, so the display counts | `StopFailure` | Not known |
| Other runtimes with a hook | Not known | Not known | Not known |
| Runtimes with no hook | None | OSC `error`, if they report it | Not known |

More results for Claude Code:

- A line that arrives in a turn with no more tools: `Stop` came 0.75 s before the
  answer to the line, with no `done` between them.
- **The runtime waits for the `Stop` hook.** A test hook slept for 4 s. `done` came
  0.1 s after the hook ended, and the turn after a background job started 0.1 s after it. A
  short turn for a prompt that a person queued ended 0.7 s after it. A `Stop` hook can refuse
  the end of a turn, so the runtime must wait for it. The hook of Prowl waits up to 250 ms for the app.
- The end of a background job usually starts a new turn with a new `prompt_id`. If a person
  stops the job in `/tasks`, `done` comes with no `Stop`.
- `UserPromptSubmit` comes when a person queues the prompt, with the ID of the turn that
  runs. Thus it does not show the start of a turn, and Prowl does not use it.

`agents wait --until idle` also waits for a background job. This is the idle veto of
[064](../064-agent-completion-signals/000-plan.md) and does not change here.

### Limits

- The tracker is in memory. After a restart of the app, a turn counts when its
  end arrives after the start.
- If a hook is lost, its turn does not count. If the hook of a pane is not available,
  the display counts.
- If a later version of Claude Code does not wait for its `Stop` hook, rule 3 is not safe.
  An item that arrives after the next turn started and before the hook process of the last
  turn started would count one turn too early. All other orders count at the correct turn or
  later. Repeat the test with the slow hook before you add a runtime to `namesTurns`.
- An unread item that arrives while the display shows work between two turns can count one
  turn too late. This is usual only while a background job runs.
- A runtime that keeps `working` for a background job and has no turn ID in its hook,
  for example Oh My Pi, counts when the job ends, as before.
