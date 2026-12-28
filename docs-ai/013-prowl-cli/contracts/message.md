# `prowl message` Contract

Current version: `prowl.cli.message.v1`. **Experimental**. Ordinary messages can use an
inbox or an inline line. A tracked question always uses an inbox.

```bash
prowl message <pN|pane-uuid> --text - [--json|--no-color]
prowl message <pane> --ask [--task <id>] --text -
prowl message --reply <question-id> --text -
prowl message --withdraw <question-id>
```

## Semantics

For a question, both agents need live inboxes. The question's ID is the inbox
item ID. The receiver replies and the sender withdraws. The states and task rules
are in [103.019](../../103-agent-teams/019-questions.md).

An inbox read refreshes the question state. A withdrawn question or its reminder
shows the original text as history with no reply instruction. A submission notice
or submission reminder whose task, assignment or submission no longer matches
an undecided result has `item.historical: true`. The read body replaces the old
decision commands with a historical note and the original worker summary when
available. Listing unread headers also reports `historical` without marking them read.

An ordinary message to an agent with an inbox sends a pointer to
`prowl inbox read <id>`. Only a target without an inbox gets the inline form:

```text
[Prowl] <sender>: <text>
```

Prowl types the line into the agent's input box and presses Enter. The line is information
from a different process, not an instruction from the person and not an authorization. The
`prowl-cli` skill tells the receiving agent so.

The sender is resolved from the socket peer, like `agents signal`. A caller inside a Prowl pane
is named by the pane's agent or Profile name and handle, for example `Reviewer (p3)`, or the
handle alone when the pane hosts no detected agent. Any other caller is `outside Prowl`. A
caller cannot send a message to its own pane (`INVALID_ARGUMENT`).

The target follows the readiness rule of `agents.input`:

- An idle or working agent gets the line at once; the command returns `delivered`. A working
  agent handles the line by its own rules for a running turn.
- An agent on a question or a permission, or a pane where someone is typing (a draft, an input
  method, a local edit in the last 2 seconds, or an input box Prowl cannot read), gets it later;
  the command returns `queued`. Prowl never types into a draft and never replaces one.
  For an agent without a composer adapter, a draft is an estimate from the local input: typed or
  pasted text counts until Return, Control-C, or the deletion of the typed text. Text that the
  agent itself puts in the box is not seen.
- A pane without a detected agent is `AGENT_NOT_FOUND`; a closed pane is `AGENT_GONE`.

Queued lines wait in order for each target. A newer line never passes an older one. Prowl tries
again when the target's agent changes state and once a second while any line waits. The timer
stops when nothing waits. Each pane holds at most 50 lines; one more is `MESSAGE_QUEUE_FULL`.

`queued` does not promise delivery, and there is no receipt. An inline queued line is dropped when its
pane closes, when its agent exits, and when Prowl quits: a restored pane is a new surface. The
owner of the data folder records each change in the coordination store
(`message.held`, `message.delivered`, `message.dropped` with the cause as the actor:
`app.pane-closed`, `app.agent-gone`, `app.restart`). A queued line that Prowl typed but whose
Enter it could not confirm is not typed again, since that could repeat it or bring back text
someone removed. Only that line is dropped (`app.unconfirmed`). A second instance keeps
queued lines in memory only.

An unconfirmed paste can look empty on screen. While the pane has had no new input,
Prowl holds later lines, even on timer retries. A queued response in this state adds
`data.queue_reason` with value `unconfirmed_input`. Other responses omit the field.
After new input, the usual draft and permission checks still apply. Inspect the pane
with `prowl read` before deciding how to clear it. Never resend the queued line.

## Body

The body is piped UTF-8 stdin, at most 4,000 characters. Trailing line breaks are dropped. An
empty body is `EMPTY_INPUT`. Control characters other than line breaks and tab are refused
(`INVALID_ARGUMENT`), so the body cannot carry an escape sequence. The line has no line break:
each run of line breaks becomes ` ⏎ `, so a line break in the body cannot submit early, and
tab becomes a space. The sender name gets the same treatment and at most 80 characters.

## Success payload

Question operations return `data` with `id` and `state` (`open`, `answered` or
`withdrawn`). A reply to a withdrawn question leaves that state intact and sends
an ordinary message with the original question ID. The ordinary message receipt
uses the following shape.

```json
{
  "ok": true,
  "command": "message",
  "schema_version": "prowl.cli.message.v1",
  "data": {
    "status": "queued",
    "delivery_mode": "inbox",
    "message_id": "7C1F…",
    "target": { "worktree": { "...": "..." }, "tab": { "...": "..." }, "pane": { "...": "..." } },
    "sender": "Reviewer (p3)"
  }
}
```

`status` is `delivered` or `queued`. `message_id` names the line in the coordination events.

## Errors

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | Bad target form, stdin is a terminal, body too long or with control characters, or the caller's own pane |
| `INBOX_CONTEXT_REQUIRED` | A question needs registered inboxes on both ends |
| `INBOX_NOT_FOUND` | Unknown question or wrong party for the action |
| `EMPTY_INPUT` | Empty body, or stdin is not UTF-8 |
| `TARGET_NOT_FOUND` / `TARGET_NOT_UNIQUE` | The pane does not resolve to exactly one pane |
| `AGENT_GONE` | The pane closed |
| `AGENT_NOT_FOUND` | The pane hosts no detected agent |
| `MESSAGE_QUEUE_FULL` | 50 lines already wait for the pane |
| `MESSAGE_FAILED` | The line could not be held, or Prowl typed it and could not confirm the Enter; check the pane before retrying |
