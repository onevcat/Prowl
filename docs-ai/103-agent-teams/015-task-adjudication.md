# A4c — Adjudicating a submission

## Part 1. A receipt and a decision (#1275)

A worker answers a task. The giver can wait for that answer immediately. Outside a
Mission the giver may leave it there, accept a success, return either outcome with a
reason, or cancel. A decision never edits the worker's summary. The dispatch ID stays
the same across returns.

| Giver command | Version to send | Effect |
| --- | --- | --- |
| `task accept` | Assignment and submission | Record acceptance of a success. |
| `task return --reason -` | Assignment and submission | Save the reason, increment the assignment and queue a new pointer for the live holder. |
| `task cancel` | Assignment, plus submission if present | Keep a submitted receipt. For unfinished work, end the wait with an abandoned record. |

The socket peer identifies a pane. The worker and the giver can read. Only the worker
can answer and only the giver can adjudicate. An external CLI has no stable giver
pane. It can wait and use the existing `agents dispatch-abandon` on open work, but
cannot accept, return, cancel or move. Abandon retains its outside-Mission authority
and reason replay rules. A prompted launch uses the same rules as a dispatch.

A giver that resumes in another pane loses adjudication authority here. A binding
captures the giver's agent ID when available for A6b. It does not grant access by
that ID yet. A return checks the original live pane and evidence epoch and requires
space in its input queue. An unavailable holder leaves the submission intact.

## Versions and ordering

Each fresh answer appends one immutable summary and facts. Submission numbers count
answers, independent of assignment numbers. A completed A4b record reads as submission
1 with unknown facts. The current assignment has no submission while awaiting a new
answer. Send back exactly the versions from the read. A stale command gets the
current assignment, submission when present and record, without a write.

Identical answers replay the original receipt. Repeating an acceptance or cancellation
replays the decision. A return may be replayed with the same reason while the new
assignment is pending. A third return is refused. B2 will add escalation.

The main actor checks the versions and commits the binding, dispatch state and event
together. A new body file precedes the transaction and is removed on a write error.
A return preserves the old summary file and records a separate reason file. A waiter
that already received a submission keeps that receipt even if a return intervenes.
A later wait observes the current assignment. Recovery interrupts pending work.
Decisions read the prompt and any previous reason before committing. Only a
validated return or move can put an evicted receipt back into the live index. It restores
the prompt to the cache for the holder and reuses the same text in the response.

The pointer uses the same queue and draft protection as a new dispatch. Queue
entries carry the assignment, so an old line cannot become valid on return.
Cancellation during a paste waits for the existing submission boundary.

## Measured facts

Prowl samples HEAD and Git porcelain status in the holder's local checkout on
answer. An untracked file counts. Prowl enables rename detection even when
`status.renames` is disabled. Each rename Git recognizes counts once. This includes unrelated
edits in the same checkout. HEAD and status are separate reads. A missing value is
unknown. Remote worktrees do not trigger SSH. The reader allows four outstanding
probes, including stalled probes, and stops waiting after 220 ms. When a close or
another terminal signal is already being settled it skips the probe. After the
await the store checks ownership and version again before applying the answer.

## Part 2. Moving work and naming its parent (#1278)

A giver uses `task move <id> --to <pane> --assignment <n>`, including
`--submission <s>` exactly when the task has a current submission. The target
must be a different live local agent pane. Neither initial dispatch nor move
can assign work to the giver's own pane. Both compare the resolved pane UUID.
Interactive input and workflow steps keep their existing targeting rules.
No process starts. The giver and
original prompt stay with the task. A move writes one `dispatch.moved` event,
changes the binding and increments the assignment once. A pending, interrupted
or gone task keeps its last return reason. Accepted, cancelled and abandoned
tasks cannot move.

[The plan](000-plan.md) (lines 341–344, holder absent) counts moving a submission
as a return. Keep its summary and facts in history, attach the reason
“Reassigned by the giver.” and apply the same two-return limit. Moving open work
without a submission uses no return. Retrying the same move with the same
selector and versions replays only while its immediate successor is pending.
The former holder loses the right to answer. A6a resume follows the same agent
into a new pane and must also check ownership and advance the assignment.

Return and move check the destination queue before commit. The pointer carries
the new assignment, so a blocked previous pointer expires. The response and a
pending `task read` expose `status` (`delivered` or `queued`) and the same optional
`queue_reason` as dispatch. A queue entry is an attempt to deliver the pointer.
It is not an acknowledgement from the worker.

A wait already subscribed to a pending task follows each committed move. At
timeout it checks the current holder for the target, signals, screen and queue
reason even if the move event is still buffered. A receipt already observed
by the waiter stays with that submission.

A dispatch or prompted create links its child to the caller's sole open task.
With several, the caller must supply `--serves <id>`. The server resolves the
link at issuance, before launch or delivery. Only tasks currently held by the
calling pane count. The link survives reassignment and is visible as `serves`.
No decisions propagate along this link.

K2 includes the closed-holder variant in `adjudicate`.
