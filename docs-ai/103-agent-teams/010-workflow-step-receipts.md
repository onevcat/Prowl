# A4a — Workflow step receipts

An agent can start Review Loop in the pane that received an assignment. The brief,
reviews and summary each have their own receipt. After the summary the original
assignment still needs its own answer.

## Ownership

A binding in the A3 store records its purpose (`dispatch` or `workflowStep`). The
same pane can hold one pending record of each kind. A launch reserves an ID before
it knows the pane. Binding writes the purpose and pane together with the bound event.
Both ways of opening a step, launching a profile and messaging an existing pane,
use the same step purpose. The live index and receipt eviction distinguish the two
kinds. Settlement, close handling, observation and storage retries operate by ID.

- Admission checks active runs and reserved panes first (`PANE_BUSY`). A run can
  end before its queued cleanup retires the step. During this interval the second
  check can still return `DISPATCH_PENDING` for that step on a current or picked
  pane. Wait for cleanup and retry. The role idle poll checks the same step slot.
  Ordinary dispatches retain their own duplicate check and idle requirement.
- `workflow deliver` resolves the pending step and verifies the token as before.
  The step ID remains available as `dispatch_id` for `agents wait --dispatch`.
  The workflow owns its completion and cancellation. A pending step rejects
  `agents dispatch-abandon` with `DISPATCH_SOURCE_MISMATCH`. The caller can cancel
  the run or retire an interrupted ID after restart.
- `agents dispatch-complete` addresses the ordinary dispatch. With only a workflow
  step outstanding, the workflow intercept returns `WORKFLOW_DELIVERY_REQUIRED`.
  With neither outstanding, only an ordinary receipt can answer a retry.
- The two records may observe the same terminal epoch. A turn ending can raise
  incomplete evidence but cannot complete either record. Closing the pane affects
  both outstanding records.

## Restart

A3 stored the caller in the event log. The same caller can start a run or issue
a dispatch, so it cannot establish a record's purpose. Decode a binding without
a purpose as an ordinary dispatch. Recovery marks pending records of both kinds
interrupted, accessible by ID only. Neither blocks the pane after restart. This
requires no table migration and does not restart workflows.

## Verification

The existing Review Loop harness can now bind its synthetic panes to a temporary
coordination store. The two cases issue the assignment before the self-initiated
brief and while the reviewer owns the next step. Both finish two rounds and the
summary before answering the original assignment. Separate tests exercise live
message binding, both completion orders, refusal precedence, pane closure,
receipt replay and recovery of a mixed A3/A4a database. The shared scenario
file and multiple assignments per pane belong to A4b.
