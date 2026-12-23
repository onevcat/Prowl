# 103.019 — A5b: Questions

## Part 1. Ask, reply and withdraw (#1293)

A question belongs to two agents. The pane selects a recipient at creation.
The agent IDs then decide who can reply and who can withdraw. A pane with a
new occupant cannot take over either side. Both ends need live inboxes when
asking. Ordinary messages can fall back to inline delivery, which gives Prowl
no identity to route an answer to. Questions therefore refuse that fallback.

### One question, two independent states

Version 6 adds `questions` after the version 5 inbox. Its key is the receiving
inbox item's ID. The row records both agents, an optional task ID, the question
state and the ID of the first reply. The question header keeps the task version.
Bodies use the same immutable files as messages. Delivery and read events still
belong to the inbox. Reading an item can leave a question open.

| Action | Durable effect | Wake |
| --- | --- | --- |
| Ask | Insert an open question and its queued item | Receiver |
| Reply while open | Mark answered, link and enqueue a reply | Asker |
| Withdraw | Mark withdrawn and remove from unread and delivery queries | None for the asker's own withdrawal |
| First reply after withdrawal | Link and enqueue an ordinary message naming the withdrawn question | Asker |
| Replay an identical reply or withdrawal | Return the original result | None |

Each row is one transaction. A second, different reply fails. A reply that
arrives after a withdrawal leaves the question withdrawn. A late read of the
original pointer returns the original body with the current question state.
The queued pointer can be discarded before paste. A line already pasted can
still arrive, so the agent must read the item again before acting.

The first ask checks the pane's capacity. A reply or a system withdrawal is
already owed, so its pointer can wait for space like a task notice. All three
use the existing delivery queue, including input protection and its one retry
for an unread item. A receipt confirms storage. A disconnected recipient can
have an item on disk with no live destination. Restoring that route is A6b.

### Task lifetime

The holder or giver can attach an unsettled task with `--task`. Both the pane
and the agent must match the binding. At submission, only the submitter's own
open questions close. Cancellation, acceptance, return, move or final loss
of the task closes the remaining questions. Interruption and resuming the
same agent preserve them. The submitter's identity comes from the start
of the request. A pane can close during Git sampling, and a resumed agent
can submit without a live inbox. Prowl checks the assignment again after
sampling.

Withdrawal participates in the dispatch transaction, so an event write
failure rolls back both changes. When someone else causes the withdrawal,
the asker gets a system notice with the question ID. It needs no body file.
On return or move, the task pointer takes the queue slot checked before
the transaction. Notices from that transaction wait for the next free slot.

### Coverage

Both harnesses use `questions.json`. The database trace reopens at each commit.
The pane trace checks the exact pointer and Enter, the reply to an idle sender,
a stale read after withdrawal and cancellation behind a permission prompt.
The default pack runs the whole trace. Daily runs also restart at each
transaction. The existing inbox trace covers the interval between paste
and Enter.

## Part 2. Forwarding and no answer (#1301)

The receiver can use `message --forward <id>` once. The child shares the
immutable question body. It names the original as its parent and the
forwarding agent as its asker. The first destination is the named task's
giver. Subsequent hops follow `serves` only if the current receiver still
holds the upstream task. Require a live inbox and reject anyone already
in the chain. A retry returns the same child. A reply or withdrawal on
an ancestor withdraws every open descendant in the same transaction.

Version 7 adds three columns to `questions` in the migration transaction.
A blank `parent_id` denotes a root. A blank `gate_id` means that the
question itself must arrive before a turn can count. A zero `reminded`
means that no reminder has arrived. These defaults preserve open v6
questions and their delivery state. Older builds refuse v7 and lose durable
coordination until a compatible build opens the data folder again.

| Event | Effect on the receiver's obligation |
| --- | --- |
| Question delivered or read early | Start counting eligible turns |
| Turn ends without an answer | Queue one reminder and wait for its delivery or read |
| Reminder arrives | Set `reminded`. The next eligible end closes the question and wakes the asker |
| Forward | Pause until the child closes |
| Child replies or ends without an answer | Wait for that outcome to arrive, then resume with the previous reminder count |
| First late reply | Keep the closed state and deliver one ordinary message that identifies the question |

An active gate replaces older pointers in delivery queries. Any old ID
still reads back with the current state. Each transition writes its event
and outgoing mail before offering a pointer. Questions and reminders use
this single reminder path in place of the generic unread retry.

The end of a turn is not repeated, so its write uses `CoordinationPendingWrites`
(see [Locks](006-coordination-store.md)). It keeps the gate that had arrived
when the turn ended, and it runs after a delivery that the same lock stopped.
When it runs, it does nothing if the question closed, has an open child, or
has a different gate.

[A5c](022-nudges.md) replaced the way to find the end of a turn and moved the
progress of a reminder to the table `nudges` (version 8). There, the count starts
again after a forwarded question closes, and the first end of a turn does not wait
for the question item to arrive. Drafts, errors of the runtime and resets do not count. There is no new timer. A6b
will restore inbox routing when an agent resumes.

Both traces forward a worker's question through a peer to the lead. The
peer ends its turn without losing the original question. The lead gets a
reminder and then misses the answer. The peer gets the outcome and answers
the worker. A late answer reaches the peer as a plain message. Store tests
also exercise the three-level chain, retries, early reads and rollback.
