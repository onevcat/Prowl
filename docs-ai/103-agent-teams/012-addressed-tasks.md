# A4b — Addressed tasks

PR #1272 builds on the shared scenarios in #1268.

A worker can keep task X open, run a workflow and take task Y in the same pane.
Each task answers to its own dispatch ID. A4c will add move, return and acceptance.
This slice keeps the existing terminal receipt and starts each assignment at 1.

## Identity and persistence

An ordinary binding with no `task` field uses the legacy single-assignment protocol.
This covers ordinary records written before A4b. A workflow step always has purpose
`workflowStep` and never qualifies. A prompted Profile launch and a new dispatch
both set `binding.task` with the giver resolved by the router, the assignment
number and the UUID of a body file. The binding also records the holder's surface,
target and evidence epoch. A failed bind rolls back the event and removes the file.
Answering a task writes a separate summary and keeps the prompt readable.

IDs have a `j` prefix and 12 random lowercase hex digits. Issuance rejects
collisions with reservations in this instance and all historical event IDs in the
same coordination store, including cancelled records. The A3 in-memory fallback
has no cross-restart history. Its normal capacity and loss warning still apply.

Only the holder may read or answer. The CLI passes an explicit task ID, assignment
and result. The main actor checks the binding and applies the decision without a
suspension before committing. A stale assignment returns the current record without
a write. A retry with an identical answer replays the first receipt even after
another task finishes. The old command considers only a sole pending legacy
binding. A retry without the ID of X cannot close Y. No command selects a task by
the launch environment or the most recent answer.

## Delivery and recovery

Launch includes the prompt and the read and answer commands. In an existing pane
only the pointer is typed. Its ID is a lookup key. The worker verifies it with
`task read` in its own pane. Prowl submits a line to the existing runtime, including
during a working turn. It never launches a second agent to deliver it.

A task pointer or message advances the surface input generation and editing revision
for paste confirmation and Mirror. It does not extend the local editing guard for
the next delivery. Keystrokes, IME, interactive input and `prowl send` retain that
guard. The real-pane traces require both successive tasks and successive messages
to report `delivered` while working, with no delay between automated inputs.

The pointer shares the message FIFO and the 50-line per-pane limit. Binding
is the sole durable write. The queue entry is disposable because restart interrupts
every pending task. Prompt and draft protection applies to each retry. Settlement
removes a pointer from the capacity count even behind a protected line. Prowl
skips a settled task before pasting. Losing the target closes the task as gone
(pane closure or session end).

Once Prowl has pasted a queued pointer, it treats the paste and Enter as one
operation for abandonment. Stopping halfway would leave a draft that blocks an
unattended pane. Clearing keys differ across runtimes and can erase a user's edit.
The existing echo check still protects edits and limits the wait to 20 intervals
of 100 ms. When Enter succeeds, Prowl commits waiting abandonments in arrival
order in the same main actor turn, before a worker can read the ID or the next
line can go in. The pointer has no body. It tells the worker to start only if
`task read` says `pending`. Text output warns on the first line for every other
state. JSON keeps the same state field.

If an edit or missing echo prevents submission, the queue records
`app.unconfirmed` first. Text may remain in the pane. Prowl never sends clearing
keys or retries the pointer. An abandonment with a different reason then gets
`DISPATCH_ALREADY_TERMINAL`. On restart the original ID gives
`DISPATCH_INTERRUPTED` and no old pointer enters the new pane.

## After an unconfirmed paste

The pane may still show an empty composer while it holds the pasted line. The
queue compares the input generation on the surface with the one recorded
immediately after paste. While they match, neither a new automated line nor a
retry may paste. New input allows the normal draft and permission checks to run.
Prowl never clears the box or automatically repeats the unconfirmed line.

Both queued receipts expose `queue_reason` as `unconfirmed_input` in this case.
A dispatch wait error checks the exact ID again after collecting diagnostics.
Follow-up: classify other holds if the queue gains that information. Today a
question and a permission prompt share a detector state, and multiple input
protections can refuse the same line.

## Verification

The [shared traces](../../App/Tests/Fixtures/Coordination/README.md) exercise
assignment order, replay, a concurrent workflow, protected input and restart.
Store and handler tests also cover wrong callers and versions, write rollback,
queue loss, failed answers and old records. The [CLI contract](../013-prowl-cli/contracts/agents-wait.md)
defines the output and errors. Real-pane tests use the isolated Debug stub.
