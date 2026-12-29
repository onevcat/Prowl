# 040 — Submit gate attempts

A worker can report success while a review workflow still has work to do. Until the workflow ends,
Prowl owns the next action. Telling the giver to decide immediately would race the review.

## Ownership

For a successful answer on a configured seat, insert a queued attempt in the transaction that
saves the answer. The task, submission and attempt identify it. Keep the assignment for stale
command checks. Use insertion order for each member, including across a restart. A retry appends
a new attempt. The giver or the person can cancel or retry. A held submission has no decision
notice or nudge. The member continues to receive messages. Failed answers and briefs follow
their existing paths.

## Execution and recovery

Use the member as the source of a normal workflow. Record its run ID before dispatching the first
step. The existing workflow runner owns the panes, limits and steps. Release the member for the
next attempt only after the runner finishes its effects, even if the giver cancelled the previous
attempt earlier. Pausing holds new starts and step delivery. A forced close
retires the attempts in the close transaction before the app releases the panes.

Keep the run protected from history deletion until the result is saved. At startup read the run
before pruning history. An unfinished run becomes interrupted. A missing record gives no verdict.
Neither restarts automatically. Save the outcome and the notice together, so a crash can leave a
protected run awaiting collection or a complete attempt with one notice. The index in the
coordination database owns the final status. Read the state and final summary from the workflow
history directory, which can live outside the coordination store. If a notice cannot be saved,
retry collection without repeating the workflow or blocking a different member. Read the current
attempt even when opening an older notice.

## Scope and checks

C3a uses test seat configuration. It reports how the run ended. C3b adds ad hoc team configuration
and maps review evidence to a verdict. Exercise transaction rollback, duplicates, stale actions,
concurrent submissions, permission checks, pause, close and recovery with a stub workflow. Preserve
a completed run across a quit before notification and across the history retention boundary.

## Boundaries between attempts

A resumed pane can bind before its session is confirmed. A hook can confirm that session before
the detector sees the agent. Leave the attempt in the queue through both intervals. Recheck on
confirmation, failure and inbox restoration. A new session can also receive its inbox before the
workflow roster sees the agent. Keep the same attempt queued until admission sees it. Each collection
pass checks ownership again. Never launch against a different inbox owner.

A retry changes only the attempt number. Accept, return, move and cancel must echo that number
for a gated submission. Check the submission named by the command, including a repeated return.
The next pending assignment has no submission and takes no attempt number.

If the executor exhausts the ordinary index retries, keep the final row in memory until the
collector can publish it. The run still owns its place in the member queue, but other members
can finish. Losing this process before the write leaves an interrupted run on disk.
