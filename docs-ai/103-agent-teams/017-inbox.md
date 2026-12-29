# 103.017 — A5a: The inbox

## Part 1. Store and read (#1281)

A line in a terminal can come from any process. Its ID lets the recipient look up
the sender and the body that Prowl recorded. The line grants no access.

### Ownership

Each item belongs to an agent ID. For a new Profile launch, AgentRecordBook calls
`CoordinationStore.locateInbox(agentID:at:)` after the record commits. This map
lives only in memory. Moving a location removes the old one. A closed pane or
an ended agent loses its location even when saving the retirement fails.

The command router resolves the socket peer with the same process ancestry and
Codex daemon thread mapping as task commands. The caller cannot supply a recipient.
A missing location yields `INBOX_CONTEXT_REQUIRED`. An absent ID and an ID in
another inbox both yield `INBOX_NOT_FOUND`. A second instance without the store
returns `INBOX_FAILED`. These rules assume the same local trust model as A6a.

A5a does not reconnect an inbox after an app restart. Neither the last pane on
disk nor a restored pane establishes a location. The test fixture can register
the same recipient through the internal location method. No Release command or
environment switch can restore that location in A5a. The restart cases can prove persistence, reuse of
one ID and one read transition. Delivery to a resumed agent and the digest
belong to A6b.

### Storage and transitions

Schema version 5 follows the workflow index in version 4. The `inbox_items`
table stores the ID, recipient, JSON header and body file name. Before Missions,
bodies use the same private `state/coordination-bodies/` directory as tasks.
Each change and its event commit together. A failed insert removes the new file.
The header includes the sender, kind, wake flag and optional task version. Events
do not copy the body.

| Command or event | Effect |
| --- | --- |
| Enqueue | Store a queued item and append `inbox.queued`. |
| Delivery confirmed | Change queued to delivered and append `inbox.delivered` once. |
| `prowl inbox` | List queued and delivered headers in insertion order without reading body files. |
| `prowl inbox read <id>` | Load the body first. Mark a queued or delivered item read and append `inbox.read` once. A retry returns the same body. |
| The Mission of the owner closes | Mark each unread item read, so nothing delivers it later, and append `inbox.closed`. The owner did not get the body. |

An agent can read its inbox before Prowl saves the result of Enter. A later
delivery confirmation leaves the read state intact. An unreadable body or a
failed event write leaves the previous state intact.

This first part has no producer. The commands stay out of general help and
the bundled skill until messages use them. A2 message delivery, the held queue,
task commands and workflow steps keep their existing behavior.

## Part 2. Messages and pointers (#1287)

For an agent with a live inbox location, `message` first commits the original body
and an `inbox.queued` event. The header names the sender Prowl resolved and, when
available, its live agent ID. A resumed agent can identify itself as a sender
even though its pane has no inbox location yet. The receipt's `message_id` is the item ID. A storage
failure returns `MESSAGE_FAILED` before any paste. We never downgrade a failed
write to an inline message.

The receipt adds `delivery_mode`. A registered recipient gets `inbox`. Other
agents get `inline` and keep A2 behavior. This includes a second instance without
the store and a resumed agent until A6b connects the new pane. The old inbox
survives restart on disk but the resumed agent cannot read it yet.

### Delivery

The pane queue retains the order of tasks, inline lines and inbox pointers.
When a ready pane gets its first pointer, the queue reserves the next flush
for 150 ms. Roster updates and retry ticks cannot release it early. The first
sender receives the result of that submission. Adjacent pointers to the same
recipient can share one paste. The line contains only read commands and item
IDs. A sender waiting behind another entry gets a queued receipt. The usual
50-entry limit and protection of permissions, drafts, marked text, local edits
and unconfirmed input apply. Pending tasks keep their assignment checks.
At capacity, read and revoked pointers free space even behind a blocked task.
An in-flight batch keeps its slots until submission finishes. Reminders wait
for room behind older entries without displacing them.

- Before insertion, verify the location and skip items the recipient has read.
  Retry if the input box cannot take the line.
- Between insertion and Enter, keep checking the location, input generation
  and editing revision. Leave a changed composer untouched. An unconfirmed
  paste remains unread and queued on disk. Never paste it again in that pane.
- After Enter, record each delivery once. Retry a failed acknowledgement as
  a database write alone. The sender can see `delivered` before a read.
- On the transition from working to idle or done, offer still-unread IDs
  once more. Read items cannot wake an agent. A reminder creates no new
  inbox row or delivery event.

The text displays of `inbox`, `inbox read` and the shared task view (`task read`,
`task accept`, `task return`, `task cancel` and `task move`) preserve line feeds
and tabs. Other control characters render as visible escapes (ESC becomes
`\u{1B}`). The CLI leaves the stored body and JSON untouched.

### Timing limits

A message can reach the pane before the agent submits its answer and still
be read afterwards. In the first of three live trials, Claude Code queued
the pointer for its next turn. It read the request to sort the report in
reverse order only after it had submitted the report. In the other two trials
it read the message before submission and used the requested order.

Put requirements that must apply before submission in the task itself.
Check them when reviewing the answer and return it if a requirement changed.
A `delivered` receipt confirms Enter. An `inbox.read` event confirms retrieval.
Neither guarantees that the agent applied the message.

### Verification boundary

The first queued event in `inbox-states` is the stop before insertion. The
two additional stops are after paste before Enter, and after Enter before
saving delivery. Both layers also stop after each event in a batch. On restart
the private Debug fixture resumes the same stub session, waits for its ready
signal, and uses `locateInbox` and the ordinary delivery queue to retry unread
IDs. It verifies one item and one read per ID, including replays. The fixture
requires a signed private acceptance copy with matching bundle and data paths
and is absent from Release. Product reconnection remains part of A6b.

A session hook can confirm the stub before it appears in the agent roster.
Enqueuing at the hook dropped an unread pointer with `app.agent-gone` during
a restart test. The fixture waits for the resumed session, checks the idle
roster entry and asks the stub to report working. Only that observed working
entry with the confirmed agent ID restores the location. A6b must also wait
for roster readiness before redelivery. It cannot depend on a new turn starting
by itself.

### Follow-up for A6b

A single paste can contain ten separate read commands joined by `and`. The
line grows with each item, and the recipient must split it into commands.
Compare a single `prowl inbox read <id>...` call with a short prompt to run
`prowl inbox` and read the listed items. Check a batch of ten, including an
item read before the pointer arrives and a new arrival after the batch.
Preserve recipient checks and a single read transition per item. Listing
headers alone must leave the items unread.

## Part 3. Task notices (#1289)

A giver can add `--notify` to an ordinary dispatch or to a prompted Profile
launch. Issuance requires a live inbox for the caller and saves that agent ID
with the task. A missing location fails before binding or launching. Old
bindings and requests without the flag keep the default of no submission notice.

| Transition | Recipient | Delivery |
| --- | --- | --- |
| Success or failure with `--notify` | Original giver | Wake with the assignment, submission and outcome. The body includes the summary. |
| Acceptance | Holder | Stay silent until another message or task brings a pointer. |
| Move | Former holder | Wake with a request to stop the old assignment. Include its submission only if it had an answer. |

The binding identifies the recipient. Prowl resolves the sender from the live
record of the calling pane at the time of the change. If the original giver
exits and a shell accepts an answer, the notice has no sender agent ID.
A new agent in that pane signs its own decisions. This does not change who
receives submissions or which pane may decide.

Holder notices require a recorded holder ID. A missing location leaves the item
on disk. A6b owns delivery after reconnection. Return and move preserve the
giver's choice for the next answer. When the current answer changes or the giver
decides, its earlier notices remain readable but leave the delivery queue.

Prowl stages the body files and commits the task, notice and both events in one
SQLite transaction. If that fails, it removes the staged files and publishes
neither change. Replay returns the original receipt without creating another
item. Delivery starts after commit. A full pane queue defers a wake behind the
older entries. Silent notices use no slots and never produce a reminder.

A pointer can arrive late, so the giver must check the current task before
acting. An inbox read alone never decides a task.

### Follow-up. Notice visibility

A draft can block automatic delivery indefinitely. The recipient can still
list the queued item with `prowl inbox --json` and read it by ID. A task
receipt confirms the transition. It has no field for the other party's
notification. On move, `status` describes the new assignment pointer only.
Consider how to show an outstanding notice to its sender without exposing
the recipient's inbox or draft. Keep this separate from task completion.
