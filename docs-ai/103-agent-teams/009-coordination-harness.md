# 103.009 — T2 coordination scenarios

## Decision

A transition that looks correct in a fake store can still fail when a write
rolls back or the app quits. The live dispatch store now asks a value type,
`CoordinationMachine`, for a bind, a settlement or a replay. It still owns
reservations, timers, retry and publication. SQLite still recovers all pending
rows in a single transaction. This keeps the existing error and retry behavior.

The [fixtures](../../App/Tests/Fixtures/Coordination/README.md) drive two
interpreters. Swift supplies fake panes and deliveries, a logical clock,
the live dispatch store, a temporary database and the wait handler. The Python
runner drives a private Debug app and real stubs. Only that layer can verify
terminal bytes, caller identity, prompts and the lifetime of background jobs.
A step can write at most once. No wall-clock delay selects the next action.

## Invariants

After each action, including replay, check the applicable dispatch rules.

- Each bound ID has one immutable target. A live pane owns at most one pending ID.
- Live snapshots agree with disk. Protected input causes no dispatch.
- Completion belongs to the worker. Identical retries return the first receipt
  without an additional write. A conflicting retry fails.
- Receipts match their original ID, pane and summary even in reverse completion order.
- The event sequence matches the trace. After a restart only pending IDs gain an
  interruption, and no old pane is live. Every prefix ends with the same checks.

The Swift harness checks snapshots while the store owns the lock and audits
the ordered event rows after releasing it. The runner also checks the event
prefix and actors through a read-only connection between triggers. It waits for
a whole trigger because a worker can submit while the runner reads its preceding
list response. Rules for versioned tasks and Missions enter with those features.

## Isolation and scope

The two runners for measurement and acceptance share a process launcher.
The measurement script still controls language, flags and LLDB attachment.
Acceptance uses private signed copies and its own shutdown checks. An optional
Debug export captures the main window of that copy only. See the
[manual](acceptance.md) for limits and local use.

A2 and A4a are parallel work. Their additional traces belong to A4b.
T3 adds live recording. K1 still requires an independent live run.
