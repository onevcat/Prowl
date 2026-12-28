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

## Part 2. Nudges and excused obligations (#1310)

When a turn of an agent ends, Prowl looks at each obligation of that agent. An
obligation that is not excused gets one nudge. If the next turn ends with no
change, the party above gets one notice. There is no timer.

| Obligation | It ends when | Nudge to the agent | Notice to the party above |
| --- | --- | --- | --- |
| A question to answer | The agent replies, or the question closes | `reminder` with the question | `no_answer` to the sender |
| A task that the agent holds | The agent submits | `reminder` with the task | `no_action` to the giver |
| A submission to decide on | The giver accepts, returns, moves or cancels | `reminder` with the task and the decision commands | `no_action` to the giver of the task that this work serves |

An obligation is excused while one of these is true:

| Obligation | Excuse |
| --- | --- |
| A question | The agent forwarded it, and the forwarded question is open |
| A held task | A different agent holds a task that serves it |
| A held task or a submission | The agent asked a question about it, and the question is open |
| A held task | The agent asked a question about a task that serves it, and the question is open ([follow-up](#follow-up-a-question-about-the-work-below)) |
| A held task | The agent has a background job |

If an obligation is excused at the end of a turn, its count starts again after
the wait. This also applies to a question with a forwarded question. A5b kept the
previous count. An unread item or a line on its way delays only nudges and notices.
It does not delay this restart.

**One nudge.** Each obligation has its own inbox item, because each one ends at a
different time. The queue puts the items of one turn in one line, so the agent
gets one prompt.

**Only tasks with `--notify`.** This is narrower than the slice was. A giver
without `--notify` reads the result itself, for example with `agents wait`. It did
not ask for lines in its pane, and an agent that uses the old commands must not get
new ones. A submission without `--notify` also has no inbox item. The rule is in one
place, `CoordinationStore.followsTask`, because Missions can need a wider one.
A task without `--notify` still excuses the task that it serves. Questions have no
such switch, so the rule applies to all of them.

**One notice.** A submission that waits for a decision makes a notice only while the
task that it serves is excused. In other cases that task makes the notice itself.

**No party above.** A person can start the top agent, and then its submissions
serve no task. That agent gets its nudge. After the next turn, Prowl writes the
event `task.no_action` and stops. It sends no notice and keeps no open item.

**An error of the runtime.** The end of a turn with an error uses no nudge. The
giver of each held task that is not excused gets one `no_action` notice that names
the error. The next notice for an error needs a finished turn first. Questions and
submissions do not change.

**When a turn counts.** Nothing can be on its way to the agent. A line in the queue
starts one more turn, and the end of that turn counts. The second step also needs
the nudge to arrive or to be read. The first step does not need the first item to
arrive: an agent that resumed after a restart can owe a decision and have no line
for it.

An item can also arrive and stay unread, as rule 3 of part 1 says. The runtime then
starts one more turn for it. Thus the current turn does not count for a task or a
submission, and it counts only for the questions that are not in an unread item. The
line of a new task is such an item.

**An agent that settles.** After a turn that left a job or an unread item, one more turn
usually follows. But a person can stop the job, and then the display rests with no hook.
Nothing else would wake the agent, so each task and submission that is not excused gets
its first nudge at that time. This is not the end of a turn. Thus it makes no notice, and
it does not move a question.

### Storage

Version 8 adds the table `nudges`: `record_id`, `version`, `item_id`, `reported` and
`failed`. Obligations are not stored. Each check derives them from `dispatches` and
`questions`, so a command that ends an obligation has nothing more to update. The
row keeps only the progress. `version` is the assignment, or the assignment and the
submission, so a returned task starts again. The migration moves the reminders of
version 7 into this table and drops `gate_id` and `reminded`.

The events are `task.nudged`, `task.no_action` and `task.turn_failed`. The events of
questions keep their names. A reminder or a notice whose reason ended does not wake
its reader. For this check, a notice about a submission names both tasks: `task` is the
task that is late, and `undecided` is the submission.

### Checks

The `nudges` scenario plays all cases of the slice with four agents in one trace.
Each step compares the whole log, so a nudge that must not come fails the run.
`NudgeTests` covers each excuse, the order of the hook and the display, a line on its
way, an unread item, and an agent that settles.

### Limits

- A process that does not stop, for example a development server, excuses each held
  task until it ends. Prowl cannot know which task a job serves. The submissions and
  the questions of that agent still get their nudges.
- Codex does not report a background terminal, so it gives no excuse there. The
  agent can get a nudge while its job runs.
- A worker that closes or exits while its giver waits does not wake the giver. The
  task is `interrupted` and no longer excuses the parent. The next turn of the giver
  counts.
- If Prowl cannot confirm that it submitted a nudge, it does not type it again, and
  no notice follows. This is the rule of the inbox.

## Follow-up: a question about the work below

A lead holds task B, and a worker submitted task X, which serves B. The lead asks its own giver about
X. Until now the question excused only the submission of X. The lead got a nudge for B, and after one
more turn its giver got a `no_action` notice, although that giver was the one that owed the answer.

A question now also excuses the task that its task serves, if the agent that asked holds that task. One
level is sufficient: the giver of X holds B, and a different agent gave B. A question of a different
agent about X excuses nothing for the lead.

The return limit now counts the submissions that the giver sent back, not the submission number. The
two checks agree today: only a return or a move makes a new submission possible, so a submission that
waits for a decision always has one number more than the task has returns. In B2 a
new task makes a `result` report old, and the next report is then a new submission with no return.
