# Experimental mirror wire contract

All integers in binary packets are unsigned big-endian. A packet is `length:u32`,
then `kind:u8`, then payload. Length includes kind, excludes the four-byte prefix,
and must be 1…8,388,608. Unknown kinds, malformed UTF-8, missing required fields and
invalid payloads close the connection. Optional behavior is negotiated through the
`panes` capabilities.

| Kind | Payload |
| --- | --- |
| 0 | UTF-8 JSON control message |
| 1 | subscription UUID:16 raw bytes, sequence:u64, columns:u32, rows:u32, raw VT bytes |
| 2 | subscription UUID:16 raw bytes, sequence:u64, columns:u32, rows:u32, truncated:u8, UTF-8 text |
| 3 | compressed: one complete kind 0, 1 or 2 packet body (`deflate-v1`, below) |

Sequence starts at 1. VT grid dimensions are 1…1000. Text dimensions allow zero for
an unspecified test/source grid; production Ghostty sources supply actual sizes.
Truncated is exactly 0 or 1. Empty text is a replacement. JSON frame/textFrame cases
are rejected: frames must use their binary encoding. No Base64 frame content is sent.

Control JSON follows Swift Codable's associated-value enum shape: no-payload list
is `{"list":{}}`; a subscribe is `{"subscribe":{"_0":{"paneID":"UUID",
"representation":"text-v1","intent":"ifFree"}}}`. The enum and payload structs in
`MirrorProtocol.swift` define required fields. Both repositories verify identical
fixed-byte vectors, independent of encode/decode round-trip tests.

Controls: challenge, authenticate, pair, paired, authenticated; list, panes;
subscribe, subscribed, acknowledge, input, refresh, scroll, scrollResult, viewport; history, historyPage; command,
commandResult, commandReceipt; pushRegister, pushUnregister, pushStatus; compress; failure, ended, ping, pong. There is no private
Agent-state or private submission control. Command envelopes preserve the public
CLI JSON and UUID request ID. See the feature documentation for command scope.

The `launch-profile` capability permits Profile-backed background tab creation.
`launch-shell` additionally permits a background `create tab` with no `launch`
field. Neither capability permits arbitrary initial Shell input. Mac clients gate
Shell creation on `launch-shell`; existing Profile requests remain unchanged.
The Host marks every remote Profile launch `interactive`: a prompt goes into the agent as
typed, with no dispatch receipt and no completion instruction, so the `create` result has no
`dispatch` field. The CLI cannot set this field; `prowl create --prompt` keeps its dispatch.
The remote `list` command result adds optional `data.worktrees`, using the same
worktree fields as `data.items[].worktree`, to include known worktrees without
terminal panes. Clients without that field can still use worktrees from `items`.

The `profile-edit-v1` capability (docs-ai 099) permits three more commands, with the JSON of
the public CLI inputs: `{"profilesRuntimes":{"_0":{}}}`, `{"profilesAdd":{"_0":{…}}}` and
`{"profilesUpdate":{"_0":{…}}}`.

- `profilesAdd` keys: `id` (required, a UUID that the client makes), `name`, `runtime`,
  `model`, `reasoning_effort`, `execution_mode`, `duplicate_of`, `source_revision`,
  `confirm_unrestricted`.
- `profilesUpdate` keys: `id`, `base_revision` (both required), `name`, `model`,
  `reasoning_effort`, `execution_mode`, `confirm_unrestricted`.
- Absent keys are omitted, not `null`. Any other key is an invalid payload and closes the
  connection, as a missing required field does.
- A client sends these on a connection without a subscription (the roster connection), one
  command at a time: a Host allows one command in progress for each connection, and on a
  connection with a subscription the only command without a pane that it accepts is `list`.
- `profilesRuntimes` keeps no receipt. `profilesAdd` and `profilesUpdate` keep one for the
  App lifetime: the same request ID with the same body from the same device returns the first
  result, also a failure. A changed body needs a new request ID; the submit after an
  Unrestricted confirmation is such a body.
- The `profiles` result items gain `revision`, `execution_mode`, `effective_execution_mode`
  and `has_advanced`. Older clients ignore them. Results and errors are the ones of the CLI
  contract (`PROFILE_CONFLICT`, `UNRESTRICTED_NEEDS_CONFIRMATION` with `error.details`).

Fixed vector, sorted keys:
`{"profilesUpdate":{"_0":{"base_revision":"rev","id":"03F5535A-D08C-498C-B70B-C665AC8D02CB","reasoning_effort":""}}}`
is an update that clears the reasoning effort.

The `project-add-v1` capability (docs-ai 099) permits four more commands, with the JSON of
the public CLI inputs: `{"projectsSuggest":{"_0":{}}}`, `{"foldersList":{"_0":{…}}}`,
`{"projectsResolve":{"_0":{…}}}` and `{"projectsAdd":{"_0":{…}}}`.

- `foldersList` key: `path` (an absolute path on the Mac; absent means the home folder).
  `projectsResolve` key: `path` (required). `projectsAdd` keys: `path` and `expected_root`
  (both required: `expected_root` is the `root` that `projectsResolve` returned, so the
  person confirmed the project that is added).
- A path that is not absolute is refused before the command runs. Any other key is an
  invalid payload and closes the connection.
- The same roster-connection rules hold as for `profile-edit-v1`. `projectsSuggest`,
  `foldersList` and `projectsResolve` keep no receipt; `projectsAdd` keeps one for the App
  lifetime, bound to the device that sent it.
- Results and errors are the ones of the CLI contract (`docs-ai/013-prowl-cli/contracts/projects.md`):
  `FOLDER_NEEDS_MAC` (with `error.details.path` and `error.details.reason`: `denied`,
  `no_answer` or `not_tried`; a Host before the tries sends no reason) for a folder in a
  location that macOS protects and that the Mac could not read, `PROJECT_TARGET_CHANGED` (with `expected_root` and `root`), `PATH_NOT_FOUND`,
  `PATH_NOT_DIRECTORY`, `PROJECTS_FAILED` (with `error.details.added` when the project was
  stored but did not load). The `projectsAdd` result has `worktree_id` for
  `create`.

Fixed vector, sorted keys: `{"projectsAdd":{"_0":{"expected_root":"\/a","path":"\/a\/b"}}}`.

## Compression (`deflate-v1`)

A Host that lists `deflate-v1` in `panes` compresses what it sends on a connection once the
client sends `{"compress":{}}` there (docs-ai 097). A client sends it once per connection, right
after the first `panes` and before anything else it wants compressed, such as `subscribe`.
Never send it to a Host without the capability: older Hosts close on unknown controls.

From then on every Host packet is kind 3. Its payload is the next part of one raw DEFLATE
stream (RFC 1951, no zlib or gzip header, 32 KB window) that holds exactly one plain packet
body (kind byte included) and ends with a sync flush (`00 00 FF FF`). The stream continues
across packets for the life of the connection, so a client keeps one inflate state per
connection and feeds it the packets in order. The inflated body is decoded as usual; a nested
kind 3, an inflate error, or more than 8,388,608 inflated bytes closes the connection. Clients
do not compress what they send. Clients that never ask, and Hosts without the capability,
exchange plain packets as before.

Vector (one stream, three packets; made by Python's zlib, level 6), which must inflate to
`{"list":{}}`, `{"list":{}}` and `{"pong":{}}` behind kind byte 0:

```
62 a8 56 ca c9 2c 2e 51 b2 aa ae ad 05 00 00 00 ff ff
62 40 62 03 00 00 00 ff ff
02 b2 0b f2 f3 d2 c1 6c 00 00 00 00 ff ff
```

## Authentication and lifecycle

TLS uses ECDHE-PSK with ChaCha20-Poly1305. Enrollment uses identity `pair` and the
normalized temporary code. Runtime connections use the device UUID identity and
32 random secret bytes. No plain-PSK legacy suite is enabled.

TLS PSK membership alone is not treated as a device identity. Host sends its stable
hostID and a fresh 32-byte nonce. Device proves its secret using HMAC-SHA256 over
UTF-8 `device:HOST_UUID:DEVICE_UUID:` followed by nonce bytes. Enrollment proves the
code over `pair:HOST_UUID:DEVICE_NAME:` plus nonce. UUID strings use the Foundation
uppercase canonical spelling. Proofs are Base64 Data fields in control JSON.
The `pair` control can carry an optional `platform` string (`ios`, `ipados`, `macos`,
`android`). It is a display hint for the Host's device list and is not part of the proof.
The Host stores a value that it knows and ignores any other value; a client that sends
none shows with a generic icon.
Different purpose, Host, identity or nonce cannot reuse a proof.

Before proof validation only authentication/enrollment and connection heartbeats
are accepted. Enrollment persists Host-generated device ID/key before replying;
the window is consumed before another peer can enroll. Client saves before closing
the enrollment connection and reconnecting with its device credential. Host names
are display metadata, never identity. Authentication has a five-second deadline.
Failure accounting and pending TLS pools are bounded. No secret is logged.

A subscribed connection has exactly one lease. Every input, scroll, ACK, history request,
refresh and targeted command must match it. Takeover revokes the previous connection.
Delayed commands recheck authorization immediately before delivery. A command result
is not a terminal/frame acknowledgement. One unacknowledged frame per subscriber
bounds backpressure; an ACK must exactly match its outstanding sequence.

History ID/offset refer to one frozen snapshot, with fixed total and capture time.
Pages cannot overlap, skip or exceed the total byte budget. Heartbeats run every
two seconds; eight seconds without inbound traffic ends an established connection.

## Remote scroll

The additive `remote-scroll` capability permits scroll controls for both `vt-v1`
and `text-v1`. Clients without that capability must not send scroll controls.
Binary frame formats remain unchanged.

```json
{"scroll":{"_0":{"requestID":"UUID","direction":"up","subscriptionID":"UUID"}}}
{"scrollResult":{"_0":{"requestID":"UUID","sequence":42,"subscriptionID":"UUID"}}}
```

Direction is exactly `up` or `down`. Native scrollback moves by the Host pane
height minus three rows (at least one row). Application-owned scrolling receives
precision wheel input at the terminal center, adjusted for known Agent wheel units
and reserved rows. Application behavior and Host precision-scroll settings can
change the distance; this is not a fixed page-size contract. Mobile live text uses
the Host viewport; retained-text History capture remains unchanged.

There is one pending scroll per subscription. After applying input, Host waits
at least 200 ms and prefers a changed capture; after 800 ms it requests a fresh
frame even if unchanged. Existing frame acknowledgement backpressure still applies. It
sends `scrollResult` after that frame on the same ordered connection. `sequence`
identifies the fresh frame, not an application-level acknowledgement: terminal
applications may redraw later or ignore the input. Clients wait for the correlated
frame and result, allow five seconds, and never replay scroll input automatically.
Mac additionally waits for its display relay to acknowledge that frame.

`SCROLL_UNAVAILABLE` and `SCROLL_BUSY` are recoverable `failure` messages carrying
the subscription ID and additive optional `requestID`; only a matching pending
scroll is failed. Delayed results/errors cannot complete a newer scroll. Disconnect,
takeover and a replacement subscription clear pending local waits. Duplicate IDs
for the current pending or most recently completed scroll never inject input twice.
No Agent dispatch or Agent-generated completion receipt participates in scrolling.

## Scroll boundary metadata

`scroll-state-v1` is additive and requires `includeScrollState: true` on subscribe.
Only opted-in clients receive `scrollState` before every corresponding VT/text
frame, carrying `subscriptionID`, `sequence`, and optional `atTop` / `atBottom`.
Only `true` disables the relevant direction; null/missing means unknown. Clients
commit state with the matching frame (after display relay acknowledgement on Mac),
validate lease and sequence, and reset on replacement subscriptions. Boundary-only
changes participate in frame change detection. Binary frame formats are unchanged.

The Host derives native scrollback boundaries from existing SCREEN/ACTIVE geometry.
Mouse-captured TUI input and ranges that cannot be proven return unknown. No-op
scrolling is never treated as proof of reaching an application-owned boundary.

The Mac display relay suppresses canonical DEC mode enables 1004, 2031 and 2048
from snapshot replay. Focus, color and size reports belong to the original Host
terminal; enabling them in a replica would manufacture input sent back to Host.
Keyboard, paste and mouse input modes remain intact. This changes presentation,
not remote frame encoding or the original terminal state.

## Native scrollback text for terminal clients

`viewport-text-v1` is a separate additive capability. A terminal client opts in
with `includeViewportText: true` in its `subscribe` payload. Without both opt-in
and Host support, the Host never sends the additional control message.

```json
{"viewport":{"_0":{"text":"earlier terminal rows","sequence":42,"subscriptionID":"UUID"}}}
```

This control precedes each corresponding binary VT frame on the same ordered
connection. Its sequence and lease must match that frame. Missing/null `text`
selects the original styled active screen; a string, including an empty string,
selects a plain native-scrollback overlay. The client commits this presentation
only with the matching relay acknowledgement. The VT frame and its input modes
remain intact underneath. Native viewport text participates in Host change
detection even when the active VT bytes are unchanged. Binary formats are unchanged.

Per-row viewport text preserves physical wrapping. The source checks terminal
geometry before/after capture and retries transient resize mismatches on later
polls, with a finite retry bound. This is not an atomic terminal checkpoint or
an independent history archive, and does not export scrollback colors.

## Interactive Agent input

A Host advertising `agent-input` accepts structured `agentsInput` with the same
`{pane, prompt}` payload as `agentsDispatch`. The pane must be a UUID owned by the
current authenticated subscription. The command is routed as `agents.input`; it
uses the guarded paste/Enter path without creating or mutating task dispatch records or
injecting completion instructions. Unlike `agentsDispatch`, it does not wait for the turn
to end: a working agent takes the text as typed input. A blocked agent refuses it with
`DISPATCH_TARGET_BUSY`. A runtime `needs-input` signal refuses it only when the screen
detector also reports blocked, because the signal stays until the turn ends. `text-v1`
remains the mobile representation. `agentsDispatch` retains its automation semantics.

The payload takes an optional `on_draft` (`refuse`, the default, `replace`, or `discard`; docs-ai 090).
A draft or an attachment in the agent's input box refuses under `refuse` with
`DISPATCH_TARGET_BUSY` and `error.details.input`: `reason` (`draft`, `unrecognized`,
`editing`, `composing`, or `clearing` when a replacement did not leave the box empty),
`draft` (`text` as the screen shows it; `is_complete` only for one screen row without a
marker, since several rows cannot tell a soft wrap from a newline and a collapsed paste or an
image marker hides content), `replaceable` (false for an image attachment, whose clearing is
unverified), `recovery` (`stash` when the agent puts the draft back in its box by itself
after the message is sent; the same key toggles it), and `discardable` (whether `discard` would
remove it; absent on a Host from before `discard`, which rejects that value). Under `replace`, a replaceable draft is cleared the agent's own
way first — Claude Code's ⌃S stash, Codex's ⌃U line kills — under the same key guard as
`agentKeys`, and the box is re-read before the text goes in; a dim hint is never a
draft. When the box still reads as a draft after those keys, the Host sends the text all the
same and the receipt's `replaced_draft` has `cleared: false` (absent or true otherwise): the
client chose to lose that draft, and a draft that only the screen reading shows cannot be
cleared by any key. Local typing on the Mac during the keys still refuses. Under `discard`, the draft is removed so that it does not come back, for a client that
already took its text: Claude Code's ⌃E then ⌃U, only for a draft of one row (`is_complete`);
Codex's ⌃U. The receipt's `replaced_draft` then has no `recovery`. A Host that does not know
`on_draft` ignores it and refuses drafts as before.

Success has `command: "agents.input"`, schema `prowl.cli.agents.input.v1`, and
`data.input` containing UTF-8 `bytes`, `characters`, `source`, `trailing_enter_sent`, and,
after a replacement, `replaced_draft` (`text`, `is_complete`, `recovery`, `cleared`). Clients verify the
submitted byte count and Enter flag before clearing that draft revision. Failed/uncertain delivery retains the draft;
`SEND_FAILED` is uncertain, not permission to replay. Existing request-ID deduplication
and `commandReceipt` recovery apply. A missing `agent-input` capability requires a
Host update; clients must not silently fall back to `agentsDispatch` or raw input.

## QR enrollment payload (version 1)

The QR carries UTF-8 JSON, not a URL or a transport message:

```json
{"type":"prowl-mirror-pairing","version":1,"address":"192.168.1.20","port":7880,"code":"ABCDEFGH","expiresAt":1800000060}
```

`address` is a numeric IPv4/IPv6 address reachable from the phone, never a wildcard
or loopback. `port` is an integer in 1...65535. `code` uses the existing eight-symbol
normalized pairing alphabet. `expiresAt` is an integer Unix time in seconds.
Scanners accept at most 2048 UTF-8 bytes, reject invalid/expired payloads and create
a fresh connection without a saved credential. Host still enforces expiry and
single use. The payload is not persisted or logged; transport authentication and
credential storage are unchanged. Version 1 is generated by Host and parsed by
both mobile apps. Cameras are not required for manual enrollment.

### Optional Mac styled scrollback

`styled-scrollback-v1` is an opt-in capability for `vt-v1` subscriptions with
`includeViewportText: true` and `includeStyledScrollback: true`. The correlated
`viewport` message may contain `styledScrollback: { bytes, rowOffset }`.
`bytes` uses Codable Data/base64 encoding; archives are capped at 2 MiB and
zero-based offsets at 5,000 rows. Missing metadata retains the existing plain-text
fallback. No new messages are sent to text-v1 subscribers. Binary VT frames and
mobile wire behavior are unchanged.

## Pane roster fields

The `panes` reply also carries what a client needs to show the roster the way the Mac
sidebar does (docs-ai 089). All fields are optional; older clients ignore them and older
Hosts leave them out.

| Field | Content |
| --- | --- |
| `hostName` (on `panes`) | The Mac's computer name |
| `displayState` | `working`, `blocked`, `done` (idle and not looked at yet) or `idle`, as Prowl for Mac shows the agent |
| `stateChangedAt` | When the agent state last changed, ISO 8601 with milliseconds |
| `tabTitle`, `worktreeName` | The Mac tab title and the worktree name |
| `repositoryColor` | The repository color: a preset name (`red`, `orange`, `yellow`, `green`, `mint`, `cyan`, `blue`, `purple`, `pink`, `gray`) or `#RRGGBB` |
| `projectOrder`, `groupName` | The project's position in the sidebar and the name of the group that holds it; `projectName` is the sidebar name |

## Answering prompts (`prompt-respond`)

While an agent is blocked on a choice menu (Claude Code's permission and AskUserQuestion
dialogs, including the multi-select dialog and the "Review your answers" page, and Codex's
approval), the Host reads the menu from the pane's screen and sends it on `conversation-v1` as
`prompt.opened` with `source: "screen"` (docs-ai 089 S4). The prompt id is
`screen:<hash>.<n>`. The hash covers the question, the detail (such as the command to approve,
or the answers a review page submits), and every answer with its description. It does not cover
the highlight, the boxes of a multi-select menu, or text typed into the "Type something" row, so
these changes keep the prompt. `<n>` counts openings, so the same menu shown twice is two
prompts. `choices[].id` is the option's number on screen. `freeform` says the menu also has
"Type something" / "Chat about this" rows, which are not offered.

A multi-select menu has `multiSelect: true` and `choices[].checked`. When a box changes, the
Host sends `prompt.opened` again with the same id and the new boxes; a client replaces the open
prompt with that id. Choosing an option toggles its box and leaves the menu open. The choice
`submit` presses the menu's Submit row; Claude then shows its review page, which is a new
prompt.

The prompt resolves when the phone's answer is pressed, with `allowed`, `denied` or `answered`
and `decidedBy: "mirror"`. Otherwise it resolves when the menu leaves the screen, with
`unknown`.

A `text-v1` subscription that sets `includeScreenPrompt: true` on subscribe gets the same menu
as a `screenPrompt` message, so the Terminal view can answer it too:

```json
{"screenPrompt":{"_0":{"prompt":{"id":"screen:…","kind":"question","title":"…","choices":[…],"freeform":false},"subscriptionID":"UUID"}}}
```

The Host sends it when the menu opens, changes or closes (`prompt` absent). It needs no
acknowledgement. A Host that does not know the flag ignores it and sends no `screenPrompt`.

A client with the `prompt-respond` capability answers with a command on the subscription that
mirrors the pane:

```json
{"command":{"_0":{"subscriptionID":"UUID","commandRequest":{"requestID":"UUID","request":{"output":"json","command":{"promptRespond":{"_0":{"pane":"UUID","prompt":"screen:…","choice":"2"}}}}}}}}
```

The Host answers only the prompt that is open now. No IME text or local edit may be pending
(2 s). Before every key, it checks again that:

- the connection still holds the lease;
- the prompt is still open and the agent is still blocked;
- nobody started editing on the Mac;
- the screen still shows the same prompt.

It moves the highlight one row at a time, waits for the move, and presses Enter on the chosen
row. It never retries. Refusals use the common error envelope with `PROMPT_CLOSED`,
`PROMPT_CHANGED`, `PROMPT_CHOICE_INVALID`, `HOST_EDITING` or `DELIVERY_UNCERTAIN`.

## Shell commands (`shell-send`)

A Host advertising `shell-send` runs a command line in a shell pane (a pane without a detected
agent) that the connection mirrors. The command is the public `send` shape with
`trailing_enter: true`, `source: "argv"`, and no `wait` or `capture_output`. The text follows the
`agents dispatch` text rules (no control characters other than newline and tab) and the input
size limit. The Mirror Host handles it itself; it never reaches the CLI router. It refuses with
`SHELL_REFUSED` when:

- a detected agent runs in the pane;
- the terminal's foreground process group is not the shell alone, as an interactive shell
  (no script operand, no `-c`), so `vim`, `ssh`, a pipeline or a script refuse;
- the cursor is not on the input line of a primary prompt, as Ghostty's shell integration
  (OSC 133) marks it (`ghostty_surface_input_state`): a continuation prompt of an unfinished
  command, a command that runs (also a builtin such as `read` waiting for input), and a shell
  without integration refuse;
- the text has a newline, carriage return or tab and the shell has not enabled bracketed
  paste;
- IME text or a local edit in the last 2 s is pending, or someone edits during the steps;
- the connection no longer holds the lease.

It presses Control-E and Control-U to clear the line, checks the prompt again, then inserts
the text and presses Return. One-line text is written as plain bytes, so the shell's kill ring
keeps the cleared draft for Control-Y. Text with newlines or tabs is pasted. Success has `command: "send"` and
`data.input` with UTF-8 `bytes` and `trailing_enter_sent: true`. A refusal after the line was
cleared says so. Hosts before this feature do not advertise `shell-send`; clients then keep
shell panes read-only.

## Keys for agent panes (`agent-keys`)

A client with the `agent-keys` capability can press navigation and control keys in the agent
pane it mirrors (docs-ai 089 S5): the iOS Terminal key bar and Stop. A Host that also advertises
`shell-keys` presses them in shell panes too. The command is
`agentKeys {pane, keys}`. `keys` holds 1 to 8 of `esc`, `ctrl-c`, `tab`, `shift-tab`, `up`,
`down`, `left`, `right` and `enter`. `ctrl-c` can only be the last key, because it may end the
agent. Printable text is never accepted; it goes through
`agents.input` with its readiness checks. The Host refuses panes with IME text or a local edit
in the last 2 s (`KEYS_REFUSED`), and, without `shell-keys`, panes without a detected agent. It
then presses the keys one at a time. Before each key, it checks that the connection still holds
the lease, that the pane still runs the same agent (or still none), and that nobody started
editing on the Mac. A refusal after the first key says how many keys were
pressed.

## Push registration (`push-v1`)

A Host that advertises `push-v1` keeps one push registration per paired device (docs-ai 095).
A client sends these controls only after it sees the capability: an older Host closes the
connection on an unknown control.

```json
{"pushRegister":{"_0":{"pushToken":"<token>","kinds":["blocked","done"]}}}
{"pushUnregister":{}}
```

- `pushToken` is the send-only token that the push gateway issued for this device and Host:
  URL-safe Base64, 16 to 256 characters. Any other value closes the connection.
- `kinds` lists the events the device wants, at most 16 entries. The Host keeps `blocked` and
  `done` and ignores other values. A list with no known kind removes the registration, like `pushUnregister`.
- The client sends `pushRegister` again on every connection, so a new token or a changed
  setting reaches the Host.
- Only an authenticated device connection can register, and only for itself.

The Host answers both with its state for that device:

```json
{"pushStatus":{"_0":{"pushEnabled":false,"pushAllowedByMac":true,"registered":true}}}
```

The Host also sends `pushStatus` when the Mac user changes the switch or a device's
permission, so the phone can show where notifications are turned off. It goes only to that
device's connections that have sent a push control themselves: a client that never does gets
no unsolicited `pushStatus`, because older clients close on an unknown control. A connection may send at most 16 push controls; more closes it.

`pushEnabled` is the Mac switch **Send Notifications to Paired Devices** (off by default).
`pushAllowedByMac` is `false` when the Mac user turned notifications off for this device; a
new `pushRegister` never changes it. `registered` says whether the Host keeps a registration
now. Unpairing the device removes its registration.

When the gateway answers a push with `410` (it no longer knows the token), the Host drops the
registration and sends `pushStatus` with `"tokenGone":true` to the device's connections. Until
the device registers another token, the Host refuses the dropped one: a `pushRegister` with it
is not saved, and the reply carries `"tokenGone":true` too. The phone then gets a new token from
the gateway and registers again, at most once per connection. The Host keeps the dropped token
in memory only. `tokenGone` is absent in every other reply, and from Hosts that predate it.

### Push content encryption

The Host encrypts each push for the receiving device; the gateway and Apple see only the
result.

- Key: HKDF-SHA256 with the device's 32-byte secret as input key material, the Host UUID in
  its uppercase canonical spelling (UTF-8) as salt, and `prowl-mirror-push-v1` as info;
  32 bytes.
- `sealed`: standard Base64 of the Host UUID's 16 raw bytes followed by the ChaCha20-Poly1305
  combined box (12-byte nonce, ciphertext, 16-byte tag).
- Plaintext: JSON `{"v":1,"kind":"blocked"|"done","paneID":"UUID","title":"…","body":"…",
  "stateChangedAt":"…"}`. `title` is the tab and worktree name, or `Prowl` when the pane is
  gone; `body` is a short localized text for the event. `stateChangedAt` (ISO 8601) is left
  out when the Host does not know it, so a decoder must treat it as optional. A phone
  refuses any `v` other than 1 and shows the generic text instead.
- The Host and the iOS app compile the same implementation, `Mirror/Shared/MirrorPushCrypto.swift`;
  the controls' payloads and the capability are in `Mirror/Shared/MirrorPushContract.swift`, and
  `Mirror/Fixtures/push/contract.json` holds the examples that the Host, the app and the
  gateway test against.
  The phone keeps only the derived key, in a Keychain group shared with its Notification
  Service Extension; the device secret stays in the app's own group.
- `collapseID`: the first 16 bytes of HMAC-SHA256(key, `collapse:` + pane UUID), URL-safe
  Base64 without padding (22 characters).
- Test vector (also checked with an independent implementation): secret 32 × `0x07`, Host
  `11111111-2222-3333-4444-555555555555` → key
  `1e7f1b8f0c110534f475d3c51bdf3c98a0fb10d5ad60aa72cc4add9f1c702aa1`; nonce
  `000102030405060708090a0b` and plaintext `{"hello":"push"}` → `sealed`
  `ERERESIiMzNERFVVVVVVVQABAgMEBQYHCAkKC822FCs5oi5CZcjy+b8H7gVLmwX1v69/XSq/EKCoVU+w`; pane
  `AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE` → `collapseID` `6O3nw3oYaPm_Beb9LXEOnA`.

The Host posts `{"pushToken","collapseID","sealed"}` to `POST /v1/push` on the gateway. `2xx`
is sent; `410` means the gateway no longer knows the token, and the Host removes that
registration; any other result drops the event without retry.

## Conversation stream (`conversation-v1`)

`conversation-v1` is a third `subscribe` representation (capability `conversation-v1`,
docs-ai 087). It carries the agent's own transcript as normalized events instead of the
terminal screen: turns, user and assistant messages, tool start/end pairs with bounded
output and diffs, prompts that need a person, agent status, session changes, and notices.
Each `panes` descriptor says whether a pane can serve it (`conversation`: `available`,
`pending` while the Host knows the agent but not its transcript yet, or `unsupported`),
plus the detected `agent` and its `agentState`. Subscribing to an unsupported pane fails
with the recoverable `CONVERSATION_UNSUPPORTED` without closing the connection.

```json
{"subscribe":{"_0":{"paneID":"UUID","representation":"conversation-v1","intent":"ifFree","since":41}}}
{"conversationSnapshot":{"_0":{"events":[…],"gap":false,"sequence":57,"subscriptionID":"UUID","session":{"id":"…"}}}}
{"conversationEvents":{"_0":{"events":[…],"sequence":60,"subscriptionID":"UUID"}}}
{"acknowledge":{"_0":{"sequence":60,"subscriptionID":"UUID"}}}
```

After `subscribed`, the Host sends one `conversationSnapshot`: every event it retains after
`since` (or the whole retained segment without `since`), oldest first. `gap` is true when
events between `since` and the first one were dropped. `session` names the session the
retained events belong to (id, cwd, model, title, cost), kept by the Host even after the
`session.started` event itself was evicted; nil between sessions. Further events arrive in
`conversationEvents` batches on the same ordered connection. One batch is outstanding at
a time: the client acknowledges a non-empty snapshot or batch with its `sequence`, and a
wrong acknowledgement closes the connection. A batch whose events start after a gap
arrives as a `conversationSnapshot` with `gap: true` instead.

An event is `{"seq","ts","kind","source","data"}`. `seq` is monotonic per pane for the life
of the Host run, including across session changes; `ts` is an ISO 8601 timestamp with
milliseconds; `source` names the Host input (`transcript`, `hook`, `osc`, `native`,
`screen`, `host`); `data` is the payload family that `kind` selects. Clients ignore kinds
they do not know. Kinds: `session.started` / `session.updated` / `session.changed` /
`session.pending` / `session.ended`, `turn.started` / `turn.completed`, `user.message` /
`user.queued` / `user.unqueued`, `assistant.message` / `assistant.reasoning`,
`tool.started` / `tool.completed`, `agent.status`, `prompt.opened` / `prompt.resolved`,
`context.compacted`, `subagent.started` / `subagent.completed`, `notice`. Long text is
bounded (`{"text","truncated","totalBytes"}`). Hidden reasoning is never sent:
`assistant.reasoning` carries as `summary` only text the agent itself shows in the pane (Codex's
reasoning summary, Claude Code's visible thinking). The Swift
model is `Mirror/Shared/MirrorConversationEvent.swift`, compiled by the Mac app and the iOS
client; both pin the same JSON vectors.

A `session.changed` or `session.pending` event starts a new segment: the Host restates
the current `agent.status` and the following `session.started` describes the new
transcript. A client that cannot tell which session it shows should fall back to the
Screen view (`text-v1`). The Host keeps a pane's conversation feed for ten minutes after
its last subscription ends, so a reconnect with `since` resumes without a gap; the same
connection may subscribe its own pane again with another representation to switch views.
`input` and `scroll` are not accepted on a conversation subscription; `agents.input`
commands are.
