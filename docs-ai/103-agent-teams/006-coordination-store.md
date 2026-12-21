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

A second instance warns the user and keeps a private, in-memory dispatch store with the old
256-entry limit. The same fallback applies if the store cannot open. Disabling dispatch would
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
