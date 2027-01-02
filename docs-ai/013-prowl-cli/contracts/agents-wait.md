# `prowl agents wait` and dispatch contracts

## Status

Current versions:

- `prowl.cli.agents.dispatch.v1`
- `prowl.cli.agents.dispatch-complete.v1`
- `prowl.cli.agents.dispatch-abandon.v1`
- `prowl.cli.agents.wait.v1`

- `prowl.cli.task.gate.v1`
- `prowl.cli.task.accept.v1`, `prowl.cli.task.return.v1`, `prowl.cli.task.cancel.v1`, `prowl.cli.task.move.v1`
- `prowl.cli.task.read.v1`, `prowl.cli.task.done.v1`, `prowl.cli.task.fail.v1`

## Addressed tasks

```bash
prowl agents dispatch <pane> --prompt - [--serves <id>] [--on-draft refuse|replace|discard] [--json]
prowl task gate <id> --assignment <n> --submission <s> --attempt <a> (--retry | --cancel) [--json]
prowl task read <id> [--json]
prowl task accept <id> --assignment <n> --submission <s> [--attempt <a>] [--reason <text>] [--from-person] [--json]
prowl task return <id> --assignment <n> --submission <s> --reason - [--attempt <a>] [--from-person] [--json]
prowl task move <id> --to <pane, seat or member> --assignment <n> [--submission <s>] [--attempt <a>] [--json]
prowl task cancel <id> --assignment <n> [--submission <s>] [--attempt <a>] [--json]
prowl task done <id> --assignment <n> --summary <text> [--json]
prowl task fail <id> --assignment <n> --summary <text> [--json]
```

A prompted Profile launch or a dispatch to a local agent creates an ordinary task.
Its dispatch ID is `j` and 12 lowercase hexadecimal digits. Prowl reserves issued IDs
across restarts of the same coordination store, including cancelled IDs. Old IDs
remain valid for wait and abandon. A pane can hold several tasks and a workflow step.

An existing agent receives a single pointer line. Working and idle agents receive
it immediately. Permission prompts, drafts, composition, recent local edits and
older queued lines hold it. The default draft policy protects the draft. Explicit
replacement or discard applies only to the initial attempt. Retries protect input.
If a Mission pause changes while Prowl clears the draft, the task can queue before
insertion. The receipt still includes `replaced_draft`. The next attempt checks the
current pauses and rebuilds the line, including any notices that can now go out.
The response adds `status` (`delivered` or `queued`) and `assignment` (1) to
`target`, `dispatch` and optional `replaced_draft`. Pointers and messages share a FIFO
of 50 per pane (`MESSAGE_QUEUE_FULL`). Concurrent delivery can fail with
`DISPATCH_TARGET_BUSY`. No idle wait is required. Remote agents cannot submit a
local receipt (`REMOTE_AGENT_UNSUPPORTED`). A queued task ends as gone on pane
close or agent exit, or interrupted after app restart. A delivered task can become
interrupted at a close or an agent exit ([below](#interrupted-dispatches-and-resume)). If Prowl cannot confirm Enter
after a queued paste, wait returns `DISPATCH_ABANDONED` with the reason. Inspect
the pane before retrying. Wait by the original ID.

A later dispatch held behind an unconfirmed paste includes
`data.queue_reason: "unconfirmed_input"`. This optional field also appears as
`error.details.queue_reason` on a dispatch wait failure if that exact task is
still queued behind the unconfirmed input at response time. Other pending tasks
in the same pane do not inherit it. New input allows normal draft checks to
resume. A permission prompt or an ordinary draft alone has no queue reason.

The app resolves the caller from the socket peer. The holder and giver can read. Only the
holder can answer. Only the dispatching pane can adjudicate. Read returns `id`, `assignment`, `giver`, `target`, `prompt` and
`state`, and the agents in `giver_agent` and `holder_agent` (see [the identity of an agent](mission.md#the-identity-of-an-agent)).
`target` is the pane of the holder at the assignment. Use the returned version. A stale version returns `TASK_STALE_ASSIGNMENT`
with the current `assignment` and `record` in details, without a write.
The summary is a nonempty single line of at most 32 KiB with no control characters.
Done and fail add `submission` to `target`, `receipt` and `replayed`. Identical retries replay the first receipt. A different answer fails with
`DISPATCH_ALREADY_COMPLETED`. A different pane gets `DISPATCH_SOURCE_MISMATCH`
(with its own open tasks as `id`, `assignment` and `brief` in `error.details.tasks`, when it has any),
a caller without a pane gets `DISPATCH_CONTEXT_REQUIRED`, and an unknown task
or workflow step gets `DISPATCH_NOT_FOUND`.

The optional `serves` field names the parent task. Dispatch and prompted create
infer the only pending task held by the caller. With several, omitting `--serves`
fails with `TASK_ID_REQUIRED`. An explicit ID outside that set is `INVALID_ARGUMENT`.

Dispatch and move reject the giver's own pane with `INVALID_ARGUMENT`.
Move takes a different live local agent pane and the same versions as cancel.
It keeps the task ID and increments the assignment. A submitted move consumes
one return. A pending, gone or interrupted move keeps the prior reason. Repeating
the same move while the new assignment is pending replays it without delivery.
A pending read, return or move includes `status` (`queued` or `delivered`) and may
include `queue_reason: unconfirmed_input` while queued.

The read shape includes `viewer` (`giver` or `holder`) and `awaiting_decision`.
The latter is true precisely when the current assignment has a submission but
no decision, including a failed submission. Neither field grants authority.
Older responses may omit both. In that case check for a submission without
a decision and verify the caller's role separately.

A submitted read includes `submission`, `summary`, `outcome` and `facts`. Absent
`head` or `changed_files` in facts means unknown. `changed_files` counts the files with
uncommitted changes, also untracked ones. It does not say how many files the work changed. The
result of a Mission brief has the committed work in `facts.since_start` and `facts.since_last_result`:

```json
{
  "start": "…", "end": "…", "commit_count": 1, "merge_count": 0, "file_count": 2, "added": 40, "removed": 5,
  "commits": [{ "id": "…", "subject": "Add the parser" }],
  "files": [{ "path": "App/Parser.swift", "added": 40, "removed": 5 }, { "path": "App/icon.png" }]
}
```

- `since_start` starts at `worktree.start_commit` of the [Mission](mission.md). It is absent when the Mission has none.
- `since_last_result` starts at the HEAD of the last result of the Mission, also of an earlier brief. It is absent for
  the first result.
- The totals count everything. `commits` (the oldest first) and `files` stop at 100. A binary file has no `added`
  and no `removed`.
- With `problem` there are no totals and no lists. `not_ancestor`: `start` is not in the history of `end`, for example
  after a rebase. `unread`: Git failed or did not answer in one second.

In a Mission, `facts.working` names the other members that worked at that moment, and
`facts.open_work` lists the [open work](mission.md) of a forced report. Decisions return the read shape plus `replayed`. A settled task
has `decision` equal to `accepted`, `cancelled` or `merged`. Only a [Mission brief](mission.md)
can end with `merged`. The merge settled the reported revision without human acceptance.
Cancel requires the submission
exactly when one exists. It preserves a submitted receipt and ends a pending wait
as abandoned. A return reads a nonblank UTF-8 reason of at most 32 KiB from
stdin. The pending read includes `reason` and the new assignment. The next
submission takes the next number. Retrying the same return while pending replays it.

`TASK_STALE_ASSIGNMENT` and `TASK_STALE_SUBMISSION` carry the current assignment,
submission and decision when present, and the current record. A failure cannot be
accepted (`TASK_INVALID_DECISION`). A third return (`TASK_RETURN_LIMIT`), an
unavailable holder (`TASK_HOLDER_GONE`) or a full queue (`MESSAGE_QUEUE_FULL`)
leaves the submitted task unchanged.

In a Mission the third return of an agent asks the party above the giver. The command succeeds, the task does not
change, and `question` has the receipt of the question. That party answers with `task return` (one more time),
`task accept` or `task cancel`, or passes the question up with `prowl message --forward`. The giver gets a reply
with the decision. When the question is with the person, only the app answers it, and a command fails with
`MISSION_NOT_PERMITTED`. The person has no return limit for the result of a Mission.

An accept includes `still_held` (`id`, `assignment`, `brief`) when the accepted task serves an open task that the
pane of the giver holds. It is absent in all other responses.

`agents dispatch-complete --outcome succeeded|failed --summary <text>` can
only answer a single pending ordinary binding without task metadata. With
addressed work, `TASK_ID_REQUIRED` lists open IDs and assignments in
`error.details.tasks`. With no work, the list is empty (`DISPATCH_NOT_FOUND`).
A workflow step alone retains `WORKFLOW_DELIVERY_REQUIRED`. The launch environment
never selects a receipt.

`--from-person` is only for the lead of a Mission. See [mission report](mission.md#the-decision-of-the-person).

## Submit gate attempts

For a gated submission, pass the current `--attempt` from the gate to `task accept`, `return`,
`move` or `cancel`. Omit it for a task without a gate or a pending assignment.

A successful submission can have a gate. Read the current assignment, submission and
`gate.attempt` before acting. The gate names a workflow and, once started, its run UUID.
While queued or running it blocks task decisions (`TASK_INVALID_DECISION`). Only the giver
or a person can cancel the attempt or retry a finished attempt. This permission also applies
to `workflow cancel`. A stale attempt returns `TASK_STALE_SUBMISSION`. A retry appends an
attempt and keeps the previous record. A cancellation ends the attempt and leaves the answer
for the giver. A gate command returns the same data as a task read. A readable task with no
attempt or an already decided task returns `TASK_INVALID_DECISION` with the reason.

The completion notice reports the run outcome. Refusal, cancellation, failure, interruption
and missing files give no verdict. Starting Prowl never repeats interrupted steps.

When a running gate needs attention, the giver gets one silent message per stop and the task keeps
waiting. Read `gate.attention` for the next step. Resuming or ending the workflow clears that
message. A refused or failed attempt can include a diagnostic in `gate.detail`. The notice gives
the retry command with the current version. To supply an acceptance reason on stdin use
`--reason -` with piped UTF-8 text. A blank reason is invalid.

Review Loop puts the verdict and its summary before the member's answer. In `gate.review`,
`verdict` is `clean`, `not clean` or `needs user decision`. The last opens a question to the lead.
Missing or unexpected outcomes and empty summaries give `not clean` with a `problem`. The
`review` and `end` samples are the worktree at the verdict and at completion. A commit identifies
the reviewed version only if that first sample was clean.

Acceptance samples the tree again. Only a `clean` verdict with all three samples clean at the
same commit allows acceptance without a reason. For any other verdict, missing verdict or
unverified version, retry the gate or pass a nonempty `--reason` to accept. A missing reason
returns `TASK_INVALID_DECISION` and shows the three versions. The actor ID (`actor`), its
`actor_agent`, optional member name (`member`), reason and final sample appear in `gate.acceptance` and in
`mission status` under `tasks[].acceptance`.

If the gate is blocked, resolve the prompt before choosing Retry in the workflow run panel.
Retrying the same blocked step keeps the original notice. The gate closes its launched role
panes when it ends. The member’s pane stays open.

## Explicit abandonment

```bash
prowl agents dispatch-abandon --dispatch <id> --reason <text> [--json]
```

Abandonment terminalizes only the coordinator's retained record. It does not stop, close,
succeed, or fail the worker. It accepts pending ordinary dispatches and interrupted records
of either kind. A pending workflow step returns `DISPATCH_SOURCE_MISMATCH`. Use
`workflow cancel <run-id>` to end the run. An identical abandonment replays the receipt.
Other terminal records return `DISPATCH_ALREADY_TERMINAL`. Later completion is rejected.

An abandoned task leaves the queue before paste. Once a queued pointer is
pasted, abandonment waits for the submission attempt. On success the app saves
the abandonment before serving the resulting read. An unconfirmed submission
abandons the task with its own reason. A conflicting reason then returns
`DISPATCH_ALREADY_TERMINAL`. Start only when the state is `pending`. For any
other state the holder sees a warning before the body. The giver sees whether
a decision is due or an interruption needs investigation.

The app that owns the data folder
retains bound dispatches across restarts without a count limit. When storage is unavailable
(for example, another instance owns the folder), Prowl warns and uses a separate in-memory
store. Only that fallback evicts the oldest terminal record at 256 entries and refuses a new
dispatch when all 256 are pending.

## Exact dispatch wait

```bash
prowl agents wait --dispatch <id> [--timeout 1...600] [--include-screen 1...200] [--json]
```

Dispatch mode is id-only and rejects pane, condition, and confidence options. A succeeded
receipt returns success with `mode=dispatch`, `waited_ms`, `target`, `receipt`,
current `signals`, and optional stable `screen`. Failed, abandoned, gone, needs-input,
incomplete-turn, and timeout outcomes are nonzero structured errors. For those outcomes,
`error.details` retains `mode`, `waited_ms`, `target`, the current tagged-union `record`,
available observation/signal evidence, and stable `screen` evidence when requested.

An active wait follows a pending task across moves. Timeout diagnostics use the
current assignment's target, including its screen and any `queue_reason`. A waiter
that already observed a receipt keeps that submission's target and outcome.

For `DISPATCH_FAILED`, only `error.details.record.state=completed` together with
`error.details.record.outcome=failed` confirms that the worker reported failure. If automatic
settlement exhausts its storage retries, active waiters get `DISPATCH_FAILED` with a pending
record and no screen. A new wait that cannot read or persist the result returns the same code
without `error.details`. A pending or absent record does not justify another dispatch. Restore
storage access and retry the wait with the original ID.

`turn-ended`, matching `session-end`, and surface close open a 300 ms completion-priority
window. A completion arriving inside the window wins; otherwise waits report
`DISPATCH_INCOMPLETE`, retained `AGENT_GONE`, or `DISPATCH_INTERRUPTED` (below). Detector removal alone is diagnostic. Multiple
waiters are non-destructive. After the owner restarts, completed receipts retain their original
target and outcome. Pending records become `interrupted`. Waiting on one returns immediately
with `DISPATCH_INTERRUPTED` and a record containing only `id`, `state`, `created_at`, and
`interrupted_at`. The old pane cannot provide a live screen or accept completion.

## Interrupted dispatches and resume

A dispatch that binds to a pane with a live agent record saves its `agent_id` in the binding.
When that pane closes, or the Profile launch of that agent ends while the pane stays (the agent
exits, with or without a `session-end`), the same 300 ms completion-priority window opens. A
pending plain dispatch whose agent can resume (a runtime with a resume form and an `exact`
session) then becomes `interrupted` with the actor `app.pane-closed` or `app.agent-gone`.
Without a record, a resume form, or a session, a close settles it `gone` (`surface_closed`) as
before, and the end of a launch settles it `gone` (`session_end`, actor `app.agent-gone`). A
workflow step is never interrupted this way: it is gone. A queued pointer that the pane never
received is gone too (A4b). A detector removal that does not end the launch, and a dispatch
that a later agent in the same pane got, settle nothing.

For `DISPATCH_INTERRUPTED`, `error.details` adds `cause` (`app.restart`, `app.pane-closed`, or
`app.agent-gone`) and `agent_id` (absent when the binding has none, for example a binding from
before resume, or a pane without a record). The message names `prowl agents resume <agent_id>`.

`prowl agents resume <agent_id>` makes the interrupted plain dispatches of that agent pending
again when the new pane hosts the agent. Prowl checks each dispatch at that moment: one that
was abandoned, settled, or moved since the call started stays as it is. The binding moves to
the new pane and its current evidence, keeps `agent_id`, the giver and the prompt, and a task
gets the next `assignment` (`dispatch.resumed`, with the caller of `agents resume` as the
actor). An answer with the old assignment returns `TASK_STALE_ASSIGNMENT`; the old pane gets
`DISPATCH_SOURCE_MISMATCH`. Workflow steps stay interrupted. Prowl never resumes by itself. The
resumed agent gets no new pointer: continue it with `prowl message`, and let it read the task
again with `prowl task read <id>` for the new assignment.

Observed outstanding work from either the selected log root or the process-scoped
native provider prevents Idle admission to condition waits and workflow
readiness. A native Idle on an unmatched screen can supply heuristic evidence;
it still requires the existing stabilization and cannot satisfy exact confidence
or a task receipt by itself.

## Generic condition wait

```bash
prowl agents wait <pane> --until idle|blocked|changed|exit \
  [--timeout 1...600] [--min-confidence auto|exact|high|heuristic] \
  [--include-screen 1...200] [--json]
```

The pane is resolved once to a stable target. `changed` requires a post-baseline revision.
`exit` is satisfied by an exact `session-end`, by surface closure, or — when no `verified_live`
channel can report `session-end` (Codex's notifier, OpenCode's relay, a manually launched
agent) — by the detector losing the agent for two seconds while the surface stays live; a
channel that reports `session-end` makes that signal or surface closure the only exit
evidence. Surface closure satisfies `exit`; for `idle`, `blocked`, or `changed` it returns
structured condition-mode `AGENT_GONE` immediately.
Exact/high current-epoch cooperative evidence wins. `auto` may fall back to a heuristic
idle/blocked match only after the observed detector state has remained unchanged for two
seconds (signals do not restart that window: a matching one resolves the wait exactly, a
contradicting terminal one suppresses the fallback, and a `progress` or `session-start` leaves
it to the labelled heuristic), and only while no covering `verified_live` channel holds a
terminal signal (a channel that has only reported `session-start` does not suppress the
fallback; one holding an opposite level does, so exact evidence is never overridden by the
screen). `changed` never falls back while such a channel exists.
Higher minimum-confidence settings reject weaker
evidence rather than relabelling it.

`idle` and `blocked` are state observations, not edge detectors. The active terminal signal
present when the wait was armed satisfies the condition only when the screen detector
corroborates it (`idle`/`done` for `idle`, `blocked` for `blocked`); a signal that arrives
after arming satisfies it on its own. `changed` is the edge wait. The reported
`observation.status`/`raw_state` are the detector's view at match time; `source` and
`confidence` describe the evidence that matched.

A pane with no detected agent is not an immediate failure: the wait polls for up to
`agentAppearanceGraceMilliseconds` (10 s), bounded by `--timeout`, and only then fails with
`AGENT_NOT_FOUND` carrying condition-mode details (`waited_ms`, `target`, `signals`, optional
`screen`). Once an agent has been seen, its later disappearance does not end an `idle`,
`blocked`, or `changed` wait.

Evidence is bound to PID plus process start time and, when known at exact/high confidence,
the current session id. A dispatch launch accepts its first detected process generation only
when that process started within ten seconds of binding; a later-started process is a
replacement epoch even if the original runtime escaped detection. Medium-confidence session
guesses remain diagnostic and never bind or rotate an evidence epoch. PID reuse, delayed
children, replaced sessions, mismatched sessions, and unverifiable sessionless signals remain
diagnostic only. Generic success and timeout
details report the actual source, confidence, timestamp, revision, and current signal channels.

When requested, screen evidence reads the detection buffer every 200 ms until unchanged for
800 ms, capped at two seconds, and returns only the requested trailing lines. Success payloads
and structured wait errors both retain it. It is evidence, not completion proof.

## Cancellation and schemas

After consuming a request frame, the app monitors the Unix peer without consuming response
bytes. EOF, unexpected extra input, or task cancellation cancels the route and unregisters
wait-store subscribers promptly; no response is written to a disconnected peer.

All dispatch records and wait mode/screen payloads are strict tagged unions with
`additionalProperties: false`. Errors may include governed `error.details`; legacy errors
omit it. Canonical executable schemas live in
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).
