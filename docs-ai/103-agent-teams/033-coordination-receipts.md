# 103.033 — What a coordination receipt proves

## Context

A worker's report ends a wait for a result. The giver can still owe a decision.
The same warning told both panes to avoid starting work, and an old notice could
keep telling the giver to accept an answer after a return. At hook ingress the
app also reported an event as current while waiting to identify the process.

## Change

- `TaskCommandHandler` identifies the viewer after authorizing the caller. It
  derives `awaiting_decision` from the current submission and decision. This
  keeps the meaning of `completed` and the two final decisions intact.
- `CoordinationInbox` checks the assignment and submission number at read time.
  It can display a historical summary from the immutable submission file without
  replaying old instructions or borrowing a later answer. A withdrawn question
  keeps its text. The reader sees that no reply is due.
- The native hook handler preserves the difference between deferred, accepted
  and rejected events. The existing `unbound` warning explains deferral without
  adding a new binding value. Confirmation and evidence handling stay in the
  observation store.

These are projections. They add no persisted state, delivery, automatic decision
or authority. Older task payloads retain the conservative holder warning.

## Contracts

See [tasks](../013-prowl-cli/contracts/agents-wait.md),
[inbox](../013-prowl-cli/contracts/message.md) and
[hook receipts](../013-prowl-cli/contracts/agents-signal.md).
