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
  - the allow-list and `validate` take the three commands. Before a receipt is kept,
    `validate` checks that the ID is a UUID and that the text of the request is at most
    `MirrorWire.maximumInput` bytes: a kept request stays in memory for the App lifetime, also
    one that the command then refuses. The command checks every field and answers with its
    own errors;
  - `profilesRuntimes` is a read and keeps no receipt; the writes keep one;
  - **device-bound repeats** (shared with C1b): `execute` takes the device of the
    authenticated connection, and a repeated `command` gets the retained result only on a
    connection of the device that made the request. The rule covers every command that is
    repeated this way, also `create`: a request ID is random, so no correct client meets it.
    The `commandReceipt` query of a pane keeps its rule, the pane lease;
  - `onRemoteChange` (shared with C1b): called once for each stored change, with the device.
    A repeat that finds the Profile there (`created` false) and every failure call nothing.
- `MirrorHost`: passes the device of the connection, and lists `profile-edit-v1`.
- `ProwlApp`: the change shows as a `RepositoriesFeature.StatusToast` and writes one line to
  the unified log. The log line has the kind of change and the device ID, no names.
- `WorktreeDetailView`, `ToolbarStatusView`: a window without a terminal target had no
  status view, so it showed no toast. This is the state of a Mac with no project, where the
  first remote Profile arrives. The toast drawing is now `ToolbarToastView`, and that window
  shows it as one display-only `.principal` item while a toast is set. The window with a
  terminal target does not change.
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

## Verification

- `MirrorProfileSetupTests`: add through the service with the real handler, a repeat, a
  second device, Unrestricted with and without the confirmation, update and conflict, the
  read without a receipt, a refused ID, a request over the size limit, the wire form, and a
  body with a key that stays on the Mac.
- `MirrorHostTests`: two tests wait for a retained `create` or dispatch by a second
  `execute` of the same request. They now pass the device of the connection, as the Host
  does. Without it the device rule refuses the repeat, which CI found.
- Not done in this slice: the toast in a running Debug app, with and without a project.
- The existing `MirrorCommandServiceTests`, `MirrorCommandChannelTests` and
  `MirrorLaunchModelTests` (Mac and iOS) pass. The launch model tests now use `default` for
  commands that the model never sends, so a new command does not touch them.

## Refs

PR: #1199 (stacked on #1197).
