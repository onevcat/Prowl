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
Ordinary triggers commit at most once. A task transaction can also record
`inbox.queued` immediately after its task event. The runners check both IDs
at that boundary. Delivery and read each have their own stop. The inbox trace also checks every
prefix inside a delivery batch using explicit checkpoints in the private Debug
app and the Swift harness. No wall-clock delay selects a quit point.

## Invariants

After each action, including replay, check the applicable dispatch rules.

- Each bound ID has one immutable target. A live pane owns at most one pending ID.
- Live snapshots agree with disk.
- For a `reject` step, Swift checks the simulated pane state and the absence of
  a dispatch ID for that role. Only the real-pane runner attempts delivery.
  It checks for `DISPATCH_TARGET_BUSY` on a permission prompt or draft, verifies
  that the input bytes and signal stay unchanged, and compares any draft with
  its original text.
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
A private home alone does not isolate UserDefaults. Acceptance creates a
signed copy with a unique bundle ID for each variant. Measurement uses the
same helper for an ordinary product and reuses a supplied acceptance copy.
It no longer deletes or restores the source preferences. Language, flags and
LLDB attachment stay under the measurement script's control. An optional
Debug export captures only the acceptance copy's main window. See the
[manual](acceptance.md) for limits and local use.

A2 and A4a are parallel work. Their additional traces belong to A4b.
T3 adds live recording. K1 still requires an independent live run.

## Measurement check

On macOS 27.2 (arm64), the same Debug build ran with two repositories and
four worktrees. One invocation received a pre-isolated copy. The other
received the original product and made its own copy. Both paths ran signed
copies, so the comparison cannot isolate the cost of signing. All 30 LLDB
counts matched across two rounds, five interactions and three probes.
The original preferences were unchanged after both modes and after a
separate SIGTERM during startup. The interrupted run removed its temporary
directory and private preferences.

The timing probe ran three rounds per path without LLDB. Values are medians
in milliseconds. Differences are automatic copy minus pre-isolated copy.

| Interaction | Main-thread wait, direct | Main-thread wait, automatic | Wait difference | CPU difference |
| --- | ---: | ---: | ---: | ---: |
| Idle | 24 | 30 | +6 | 0 |
| Switch within repository | 107 | 101 | -6 | -4 |
| Switch across repositories | 106 | 107 | +1 | 0 |
| Deactivate | 81 | 99 | +18 | +4 |
| Activate | 122 | 113 | -9 | -8 |
