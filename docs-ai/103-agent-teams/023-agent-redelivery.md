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

## Part 2. When to offer a digest

Isolated runs at `216252955` on 2026-12-23 used Claude Code (`claude-haiku-5-5`) and
Codex (`gpt-6-luna`). The table uses short hashes of the exact session IDs in the agent record.
Both agents read and answered a queued item after resuming.

| Runtime | Before closing | After resume | After `/compact` | Fresh conversation |
| --- | --- | --- | --- | --- |
| Claude Code | fcb55ca35c | fcb55ca35c | fcb55ca35c | `/clear` → 04f28fea06 |
| Codex | 5d510563aa | 5d510563aa | 5d510563aa | Separate run, `/new` → d74f909b4f to 9a57fafc97 |

Claude Code's roster still reported the old exact ID after the hook changed the saved ID.
Codex kept the old ID through the first reply after choosing the current worktree. The new
one appeared in the record a few seconds later. A runtime update prompt had to be dismissed
in the private Codex pane before the resume observation could finish.

Use a change between two confirmed sessions of one live launch. Its first report sets the
baseline. Repeating the same ID, including on resume, does not change an assignment again.
A managed hook takes precedence over a lagging roster. On resume use the same recovery
delivery as in part 1. Build the list of unexcused obligations again just before delivery.

The session change and the pending assignments of this agent in this pane commit in
one transaction. Each renewal logs `dispatch.renewed`. The cached versions change only
after commit. A lock delays delivery. If several reports wait together, only the final
assignment reaches the terminal. A closed or replaced launch can still save its session,
but cannot renew work for the next occupant. A workflow step has no task assignment.
