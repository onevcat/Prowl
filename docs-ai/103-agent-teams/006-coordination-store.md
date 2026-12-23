# 103.006 — A3: Coordination store and event log

## Context

A coordinator may wait for a worker by dispatch ID after Prowl has restarted. The old store
lost every receipt on quit and evicted finished receipts at 256 entries. Keeping a pane UUID
alone cannot recover the result. Restored panes are new surfaces.

## Ownership and storage

The app opens `state/coordination.sqlite` under `ProwlPaths.baseDirectory`. The CLI still
uses the socket. The state directory stays outside config sync. The app takes the existing
nonblocking `WorkflowHistoryLock` in that directory before opening SQLite. It holds the lock
until the connection closes. Only that owner migrates the schema and runs recovery.

A second instance keeps a private, in-memory dispatch store with the old 256-entry limit. Its
main window warns that receipts are lost on quit. Dismissing the warning does not retry
opening the store. Prowl tries again at the next launch. The warning stays outside the toolbar
because restoring a project can push toolbar items into overflow during startup.
The same fallback applies if the store cannot open. Disabling dispatch would
also break existing workflows, which use dispatch receipts until A4a. The fallback cannot read
or interrupt the owner's work. New operations requiring durable storage need the owner.

`CoordinationDatabase` wraps the system SQLite3 library with bound values and transactions.
Prowl already uses this library for OpenCode sessions. The queries here are short and fixed,
so this keeps the dependency set unchanged. Version 1 holds dispatches and events. Version 2
adds held messages. An unknown version fails to open without a downgrade.

## Write and recovery boundaries

- Issuing an ID reserves it in memory. Binding writes the pending dispatch and its immutable
  target. Failed creation can drop a reservation. Failed delivery after binding cancels the
  record and logs the cancellation.
- Each change commits with one ordered event containing the time, actor, kind and record ID.
  A CLI caller is identified by its pane when available, otherwise by its process ID. The
  worker pane owns completion. Prowl records its own close and restart events. Replays add
  no event.
- Summaries, abandonment reasons and held message text go into uniquely named files under
  `state/coordination-bodies/` before the transaction. A failed transaction rolls back the
  rows and attempts to remove the new file. A crash can leave an unreferenced file. No
  directory scan is needed to read a receipt.
- The live store still coalesces detector evidence and publishes results to waiters after
  commit. It retains the latest receipt for a pane's ID-less retries. Older receipts are
  looked up by ID without registering their targets as live panes.
- On opening, the owner changes all pending rows to `interrupted` and logs each change in one
  transaction. A second restart leaves them alone. `agents wait --dispatch` immediately returns
  `DISPATCH_INTERRUPTED` with the saved target and interruption time. The record can still
  be abandoned. No process is relaunched.

## Automatic settlement when storage fails

A close event and an accepted workflow step each happen once. If the first write fails, the
store keeps the intended outcome, timestamp and actor in memory and retries twice at 300 ms
intervals. A completion or abandonment that commits during a close retry wins. After both
retries fail, subscribers receive a storage failure. A later wait by ID retries the write.
Only a committed transition can publish a receipt.

A delivered or cancelled workflow step relinquishes its pane even when its receipt is still
waiting for storage. The next step can bind without repeating work. Retrying the old write
cannot replace the new pane's receipt. Binding on that pane also retries exhausted workflow
writes. Quitting before a retry succeeds leaves the durable row pending, so recovery marks it
interrupted. A prompted launch whose binding fails closes immediately with undo disabled.

## Locks

The app is the only writer, but another process can read the file, such as a diagnostic tool or the
acceptance runner. The database keeps the default rollback journal, so a commit waits until every
reader releases its lock. A write waits up to 100 ms. The wait is on the main thread, so it is
short. Opening waits up to 1 second for each write, because a failure there leaves the whole
session without a durable store. A failed SQLite call throws `SQLiteFailure`, and the log shows
the SQLite result code.

The terminal manager shares one `CoordinationPendingWrites` queue across held messages, inbox
pointers, agent records and cancellations of undelivered dispatches. Each write records something
that already happened. If a lock stops it, the queue keeps it in memory with its original actor.
The held-message timer tries the writes in order each second, even with no messages. The writes
behind it do not wait for the lock themselves, so one long read costs one wait each second, not
one for each write. Each write commits on its own, and work that needs the commit goes after the
transaction. Quitting before the retry succeeds loses the write. For a held message, the next
owner then records `message.dropped` with the actor `app.restart`.

Cancelling an unbound reservation only removes it from memory. After binding, cancellation
immediately releases the pane and ends subscriptions. Receipt and question lookups ignore the
old ID. Only the transaction retries. It deletes the pending row, records `dispatch.cancelled`
and withdraws open questions together. A commit releases the withdrawal notices and allows
cleanup of the prompt file. Nothing sends the task pointer again. A different database error
is logged and the row stays hidden for this run. If the app quits with the row still pending,
the next owner interrupts it as usual.

WAL would let a commit pass its readers. It changes the user's file, adds two companion files and,
with the system defaults, can lose the last commits on power loss. The readers are rare and
short, so the wait is enough.

## Scope and checks

A2 connects the held-message API to delivery. Workflow step receipts, session resume, event
export and Mission tables belong to later slices. Writes are synchronous with the existing
main-actor dispatch transitions. Slow disks can delay those transitions. There is no automatic
history pruning in A3.

`CoordinationStoreTests` covers restart through the wait handler, abandonment, competing
instances, reservations, more than 256 receipts, idempotent replay, migration from a version 1
fixture, held messages, rollback on event failure and rejection of a state symlink to config.
CLI tests check the strict tagged union, schema and nonzero socket response. See the
[wait contract](../013-prowl-cli/contracts/agents-wait.md) and [A3 acceptance](slices.md).
