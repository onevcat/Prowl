# 090.006 — `replace` and `discard` are best effort

## Context

A Mirror user could not send to a Codex pane (2026-12-03). Codex 0.171 wraps a status line
that does not fit the pane, and the composer reading took the wrapped rows as a draft (fixed
in PR #1191). **Replace and Send** did not help: the clearing pressed ⌃U six times in 8.6 s,
the reading did not change, and the Host refused with `reason: clearing`, `replaceable: false`.
The phone had no way forward.

The cause is structural. The same reader decides that there is a draft and verifies that it is
gone. When the reader is wrong, no key changes its reading, so `replace` cannot succeed. More
misreadings will come with new agent versions (one was seen the same day: Astra's starfield
next to the Codex placeholder).

onevcat's decision (2026-12-03): a sender who chose `replace` agreed to lose the draft. Text
that joins the rest of a real draft is acceptable; a message that cannot be sent is not.

## Change

- `AgentComposerClearing.Outcome.finished(AgentReplacedDraftPayload)` replaces `cleared`. A box
  that still reads as a draft after the keys is not a refusal; the payload has
  `cleared: false`.
- `maximumIdlePresses` (3): the key sequence stops when that many presses in a row leave the
  reading as it was. One idle press occurs on a real draft (the reading drops a trailing empty
  row), three in a row needs three empty rows together.
- `WorktreeTerminalState.deliverAgentInput` delivers after `finished` whatever the re-read
  says, and marks the receipt not cleared when the re-read is not empty.
- `AgentPromptDelivery.toleratesDraft`: for an agent whose paste echo must be confirmed (Claude
  Code, Devin), the line goes in over the reading, and Enter follows the first change of the
  reading or the end of the two-second wait.
- `AgentReplacedDraftPayload.cleared` (`replaced_draft.cleared`; a decoder reads its absence
  as true). The CLI text says `draft not cleared, sent anyway`; iOS and Android show
  "Sent. The Host could not confirm that the draft on the Mac was cleared."

## Refusals that stay

- Text being composed with an input method, or a local edit, before or during the keys.
- A key of someone else in the pane during the keys.
- A draft with no clear plan (an image attachment, Devin).
- A working or blocked agent, a pending dispatch, a pane that is gone.

## Refs

docs-ai 090 plan, [003](003-s2-adapters-and-replace.md), PR #1191;
`docs/components/cli.md`, `docs/remote-mirror.md`, `docs/remote-mirror-wire.md`.
