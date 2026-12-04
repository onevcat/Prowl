# 099.007 — C1a: the Mirror Host accepts Profile setup

## Context

Slice C1 of [000-plan.md](000-plan.md) needs B1 and B2. It is delivered in two parts so that
each half reaches iOS without a wait for the other: C1a (this record) is the Profile half and
the parts that both halves share; C1b is the project half, after B2. The plan's rules do not
change.

## Change

- `Mirror/Shared/MirrorCommand.swift`: `MirrorCommandRequest.Command` gets `profilesRuntimes`,
  `profilesAdd` and `profilesUpdate`, the case names of the CLI `Command`, so
  `MirrorCommandService` turns them into the CLI envelope as it does for `profiles`.
  `ProfileAdd` and `ProfileUpdate` have the keys of the CLI inputs. Their decoders refuse a
  body with any other key (`MirrorSetupKeys.requireOnly`): the plan asks that a request with
  a field outside the list is rejected, and a dropped key would let a client believe that it
  set Extra Arguments.
- `MirrorCommandService`:
  - the allow-list and `validate` take the three commands; `validate` checks that the ID is a
    UUID before a receipt is kept, and the command checks every field;
  - `profilesRuntimes` is a read and keeps no receipt; the writes keep one;
  - **device-bound receipts** (shared with C1b): `execute` takes the sending device, and a
    retained result answers only that device. The rule covers every retained command, also
    `create`: a request ID is random, so no correct client meets it;
  - `onRemoteChange` (shared with C1b): called once for each stored change, with the device.
    A repeat that finds the Profile there (`created` false) and every failure call nothing.
- `MirrorHost`: passes the device of the connection, and lists `profile-edit-v1`.
- `ProwlApp`: the change shows as a `RepositoriesFeature.StatusToast` and writes one line to
  the unified log. The log line has the kind of change and the device ID, no names.
- iOS: `MirrorDemoHost` and `MirrorUIFixture` answer the new cases as unsupported, so the
  client compiles. D1 gives them the in-memory behaviour.
- Docs: `docs/remote-mirror.md` (new section "Set up Agent Profiles from a paired device"),
  `docs/remote-mirror-wire.md`.

## Decisions in this slice

- **The Unrestricted rule is not repeated here.** B1 put it in the command
  ([004](004-b1-profiles-cli.md)), which a remote request passes. This slice tests it through
  the service.
- **The toast text** is "<device> added the Agent Profile “<name>”" and "… changed …", with
  "Unrestricted Agent Profile" when the stored Profile runs unrestricted.
- **No size check in `validate`.** The command limits `name`, `model` and `reasoning_effort`
  to 256 bytes, and the packet limit of the wire bounds the rest.

## Verification

- `MirrorProfileSetupTests`: add through the service with the real handler, a repeat, a
  second device, Unrestricted with and without the confirmation, update and conflict, the
  read without a receipt, a refused ID, the wire form, and a body with a key that stays on the
  Mac.
- The existing `MirrorCommandServiceTests`, `MirrorCommandChannelTests` and
  `MirrorLaunchModelTests` (Mac and iOS) pass. The launch model tests now use `default` for
  commands that the model never sends, so a new command does not touch them.

## Refs

PR: #1199 (stacked on #1197).
