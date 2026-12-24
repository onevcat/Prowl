# A6b — Items follow the agent

## Part 1. Recovering a task or an inbox (#1314)

A person explicitly resumes a saved agent. The existing runtime and exact-session checks in
[011](011-a6a-agent-resume.md) still apply. An unsupported runtime points the giver to `prowl task move`.
A workflow step stays where it was.

The resume transaction changes the record and the giver pane of each undecided, non-abandoned
task whose saved `giverAgentID` matches that record. The returned IDs refresh cached bindings
on the main actor immediately after commit. If the transaction fails, the old bindings stay in
both places. The old pane cannot read or decide on behalf of the resumed giver, even if a new
process starts there. A legacy task without a giver record keeps its original pane. No inference
from a profile, a pane title or a session string grants authority.

Each successful dispatch move counts once, including a move before another dispatch required a
retry. `agents resume` lists these IDs in `data.dispatch_ids`. On a partial failure the existing
`error.details.dispatch_ids` list still names only failures. Successful moves still get delivery.
A task gets a fresh pointer for its new assignment. A completed, cancelled or reassigned task
cannot get an old pointer past the queue's version check.

The new launch waits for session confirmation, the last dispatch attempt and a matching roster
entry. A hook can beat the roster, or the roster can precede the hook. No new turn is necessary.
The queue then publishes the inbox location and offers the current unread wake items in order,
using their existing IDs. Items already submitted stay delivered. Silent items alone cause no input.
A read item stays read. Drafts and permissions can hold delivery. Losing the launch drops its
pending delivery and records `agent.redelivery_dropped`. The inbox survives.
After confirmed Enter, Prowl records one `agent.redelivered` event for the saved agent per
restored task line or inbox batch. A later unread reminder does not count as another recovery.

A rebound task reports `queued` until its pointer is submitted, including while waiting for
another dispatch to retry, the roster, a database lock or room in the queue. If Prowl inserted
text but could not confirm Enter, it records the drop and does not paste again. The task is
abandoned with `app.unconfirmed`, just as on the first delivery. Inbox items stay unread.

The `resume` and `inbox-states` replays use the same restoration path as ordinary agents.
The stub can receive a pointer before the runner learns its pane ID. The runner checks the exact
assignment in the terminal input and the result of `task read`, including across app restart.

## Part 2. Session observations to collect before choosing the trigger

Before changing assignment on a new session in the same launch, record the exact session ID before
and after each operation below in an isolated instance. First reports and repeated reports alone
must never increment the assignment. If compaction changes the ID, pause the change for review.

| Runtime | New conversation | Compaction | Resume |
| --- | --- | --- | --- |
| Claude Code (Haiku) | `/clear` | `/compact` | `--resume` |
| Codex (Luna) | `/new` | `/compact` | `resume` |

The digest, merging several obligations into one wake-up and same-pane session changes belong to
part 2. This change does not reset the nudge counters or modify the runtime adapters.
