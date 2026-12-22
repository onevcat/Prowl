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
the same recipient through the internal location method. There is no CLI or
environment switch for this. The restart cases can prove persistence, reuse of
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

An agent can read its inbox before Prowl saves the result of Enter. A later
delivery confirmation leaves the read state intact. An unreadable body or a
failed event write leaves the previous state intact.

This first part has no producer. The commands stay out of general help and
the bundled skill until messages use them. A2 message delivery, the held queue,
task commands and workflow steps keep their existing behavior.
