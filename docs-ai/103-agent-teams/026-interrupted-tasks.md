# A6b follow-up — Interrupted tasks in the recovery digest

A coordinator can receive one result before the app quits while a second worker still
has a task. When only the coordinator resumes, reading the first result leaves it
waiting for a worker that no longer runs.

On resume or a confirmed session change, include interrupted tasks in the
[recovery input](023-agent-redelivery.md#recovery-input). Match the recorded giver
agent ID, not the old pane. Include only undecided tasks. An interruption prevents
progress even without `--notify`. It does not create an inbox item or count toward
a nudge. A workflow step has no task giver.

Keep the task ID, assignment and previous holder ID, when known. Check the snapshot
again before delivery or a drop. If a worker resumed, the task moved or the giver
cancelled it, omit the old assignment. A later interruption of a new assignment
does not replace the old one in an input that is already queued.

A task becomes interrupted about 300 ms after its pane closes. So the resume of an
agent waits for the lost tasks that it gave, and not only for those that it held.

Only the giver decides how to continue within its authority. Prowl does not resume
a worker automatically. A Codex command may still run after the pane closes or the
app quits. Inspect running work and its effects before resuming or reassigning.
