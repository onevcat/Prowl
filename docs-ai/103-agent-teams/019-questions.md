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

### Following slices

Part 2 will add forwarding and the no-answer outcome. It will count a turn
only after delivery or an early read and require one delivered reminder
before declaring no answer. A5c will replace the question-specific reminder
decision and turn deduplication in CoordinationMachine with the common
session and turn rules. Keep a single obligation and send at most one
reminder across both paths. A5b introduces no separate timer.

### Coverage

Both harnesses use `questions.json`. The database trace reopens at each commit.
The pane trace checks the exact pointer and Enter, the reply to an idle sender,
a stale read after withdrawal and cancellation behind a permission prompt.
The default pack runs the whole trace. Daily runs also restart at each
transaction. The existing inbox trace covers the interval between paste
and Enter.
