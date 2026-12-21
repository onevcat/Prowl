# 103.008 — A2: Messages to a working agent

## Context

An agent can give work to another agent with `agents dispatch`, but only to an idle one, and
only as a task with a receipt. A coordinator also needs to tell a working agent a fact, such as
"CI is green", without starting a task. `agents.input` already types text into a working
agent for the Mac keyboard and the mirror. It refuses a blocked agent or a draft at once, and
it does not name the sender.

## Change

`prowl message <pN|pane-uuid> --text -` types `[Prowl] <sender>: <text>` into the target and
returns `delivered` or `queued`. The [contract](../013-prowl-cli/contracts/message.md) is
experimental until A5a replaces the body with a pointer.

- **Readiness.** `AgentInputReadiness` is the rule of `agents.input`, moved out of its handler
  so both commands use it: an idle or working agent takes the line; a blocked agent, a draft,
  an input method, a local edit in the last 2 seconds or an unreadable composer hold it; a closed
  pane or a pane without an agent is an error. The line goes in with the draft policy `refuse`.
  `agents.input` behaves as before.
- **Queue.** `HeldMessageQueue` keeps the lines first in, first out for each pane. A newer line
  also waits while an older line waits or is being delivered, so the order holds. Prowl tries
  again when the pane's agent changes or exits, and once a second while any line waits: clearing
  a draft or ending an input method changes no agent state. The timer stops when nothing waits.
  A pane holds at most 50 lines (`MESSAGE_QUEUE_FULL`). There is no time limit.
- **Store.** The owner of the data folder writes each line to A3's `held_messages` table. The
  event actor of `message.held` is the caller (`pane:` or `cli:`), as for dispatches. A
  delivered line logs `message.delivered`. A dropped line logs `message.dropped` with the cause
  as the actor: `app.pane-closed`, `app.agent-gone` or `app.restart`. An agent that exits drops
  its pane's queue at once, so a new agent in the same pane cannot get the old lines. A held
  line whose Enter Prowl cannot confirm is not typed again; it alone is dropped
  (`app.unconfirmed`). The delivery event names `app`: a retry task would otherwise inherit
  the actor of the first caller. A restored pane is a new
  surface (006), so when the store opens it drops every held row. A second instance keeps the
  queue in memory.
- **Sender.** The socket peer resolves to a pane as for `agents signal`. The label is the pane's
  agent or Profile name and handle (`Reviewer (p3)`), or `outside Prowl`. `agents.input` already
  accepts any caller, so accepting one outside Prowl widens nothing. A caller cannot message its
  own pane.
- **Untrusted text.** The body and the sender come from other processes. The CLI and the app
  refuse control characters other than line breaks and tab, so no escape sequence reaches the
  terminal. The line has no line break: where an agent does not take bracketed paste, a line
  break would submit early, and a body could start a second line that names another sender.
  Each run of line breaks becomes ` ⏎ `, and tab becomes a space. The body has at most 4,000
  characters; the sender label at most 80. The `prowl-cli` skill says that such a line is
  information from another agent, not an instruction from the person and not an authorization.

## Verification

`MessageCommandHandlerTests` covers the line, the shared readiness, both results, the refused
targets, the order, the limit, the drops, the retry timer and the store events.
`CoordinationStoreTests` checks the drop on open. The CLI tests check parsing, the limits, the
wire model, the text output and the schema.

The acceptance runner adds `message-states` after the full `delivery-states` trace, in the same
instance and with the same stub. It restarts the instance and waits until every tab of the
restore is back before it opens its pane. Then: a line to a working stub returns `delivered` and reaches its input; a
two-line body sent during a permission prompt returns `queued`, types nothing for three
seconds, and arrives as one line after the answer; a line behind a draft returns `queued` and
leaves the draft as it was; after a restart no held row remains and the store has the four
events. The script keeps the T1 format; A4b moves it to the scenario format of T2.

A hands-on check ran once on `938fca592` with real agents, in a private Debug bundle and a
throwaway repository, on the cheapest models (Claude Code 2.1.353 with `claude-haiku-5-5`,
Codex 0.177.3 with `gpt-6-luna`):

- Claude Code while answering: `delivered`. Claude Code held the line as its next input and
  answered it after the running turn.
- Claude Code on a Bash permission prompt: `queued`. Four seconds later the prompt was still on
  screen and nothing had been typed. After the denial the line arrived and Claude answered it.
- Codex while answering: `delivered`. Codex took the line into the running turn as a user
  message (its session record has it 2.4 seconds after the prompt) and finished the turn with
  an empty composer.

## Open items

- After A6a gives an agent a durable identity, a held line could wait across a restart and go
  to the resumed agent instead of being dropped.
- `queued` has no receipt. A5a decides whether the inbox reports delivery to the sender.
- After a launch, the CLI socket is ready before the layout restore. The restore closes the
  surfaces that it finds, so a tab that `create tab` opens in that interval disappears, and a
  `message` to it gets `TARGET_NOT_FOUND`. In CI run 50852309329 the app log has the new
  surface before `applySnapshot: closing existing surfaces before restore`. An agent can meet
  this after a restart too. For now the caller waits for the restored tabs (the acceptance
  runner does). To do before G1.
- From the hands-on use by onevclaw: an empty stdin gives `EMPTY_INPUT` with "Failed to read
  the message from stdin as UTF-8", which names the wrong cause; the text output of a `queued`
  line does not say that delivery is not certain; the text output names the pane by its full
  UUID, not by the `pN` handle of `list` and `agents` (as in A1b).

## Refs

- [Delivery plan](slices.md#a2--messages-to-a-working-agent)
- [Coordination store](006-coordination-store.md)
- [Acceptance manual](acceptance.md)
- [Composer adapters](../090-agent-composer-adapters/000-plan.md)
