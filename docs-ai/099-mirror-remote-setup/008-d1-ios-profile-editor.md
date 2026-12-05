# 099.008 — D1: iOS command queue and Profile editor

## Context

Slice D1 of [000-plan.md](000-plan.md), on the Profile half of the Host ([007](007-c1a-host-profile-setup.md)).
A person with only the phone can now make an Agent Profile, or change one, from New Session.
Add Project (D2) uses the queue and the repeat rules of this slice.

## Change

- **Command queue** (`MirrorHostSession.command`): the commands of the connection without a
  subscription go out one at a time, in the order of the calls (F12). A caller that is
  cancelled while it waits leaves the queue. A timeout or a cancellation of the command in
  flight ends only the wait on the phone, so the next command first opens the connection
  again. `command(_:requestID:)` lets a write keep its request ID. The present `list`,
  `profiles` and `create` of New Session go through the same queue.
- **Repeat rules** (`MirrorSetupChannel.write`, `MirrorProfileSetup.swift`): a write is
  repeated with its request ID only on a connection of the Host run that the request was
  first sent on (at most two repeats). When the Host started again, or cannot be reached,
  nothing is repeated. The session tests the run inside `command`, at the moment of each send
  (`MirrorHostSession.CommandRun`): after a timeout the old connection still looks ready and
  the next send opens a new one, so a test by the caller would compare the old run.
- **Editor** (`MirrorProfileEditorModel`, `MirrorProfileEditorView`): new from fields, new as
  a copy, and edit. It reads `profiles runtimes` for the fields of each agent. An edit sends
  only the changed fields; an empty model or effort clears the field. It handles:
  - `UNRESTRICTED_NEEDS_CONFIRMATION`: a confirmation, then the same request with
    `confirm_unrestricted`, a new request ID and the same revisions;
  - `PROFILE_CONFLICT`: it reads `profiles` again, keeps the fields that the person edited,
    takes the Mac's values for the rest, and waits for another Save. For a field that both
    sides changed, the sheet shows the value of the Mac ("On the Mac now"), which a Save
    replaces. A copy whose source changed is merged the same way, by field;
  - a Profile that the Mac already has under the ID of this sheet's new Profile (an earlier
    save of the sheet arrived, its answer did not). Both ways to learn it, an answer with
    `created` false and the read after a lost response, go through one step (`adopt`). The
    save is done only when that Profile is what the draft says now. With the same agent and
    the same source, the sheet goes on as an edit of that Profile, and the next Save sends
    the differences with its revision. With another agent or another source, an update
    cannot make that Profile what the draft says: the draft gets a new ID, the sheet says
    that the earlier Profile stays, and the next Save adds the draft as another Profile;
    The origin that the stored Profile is compared with is the one of the first add whose
    answer was lost. An add that the Mac refused stored nothing and leaves no record, and a
    read that shows no Profile with the ID removes the record (review follow-up, its own PR);
  - an agent change on the Mac while the sheet is open: the draft shows the agent, model,
    effort and mode of the Mac, keeps the name that the person typed, and says so;
  - a lost response after a Host restart, or an unreachable Host: it reads `profiles` and
    reports the save as done only when the read shows it (an add: the Profile ID; an update:
    each requested field, compared with the stored form, which is trimmed and has no value
    for an empty model or effort). Otherwise the draft stays with a message.
- **New Session** (`MirrorLaunchView`, shared `MirrorLaunchModel`): the Profile menu ends with
  "New Profile…" and "Edit “<name>”…" when the Host lists `profile-edit-v1`. After a save the
  model pins the saved Profile (`pinnedProfileID`), which has priority over the last Profile
  of this device and over the default choice, also after a reload (F7). The message stays
  because the model stays. `loadFailed` separates a failed load (Try Again) from a Mac with
  no items; a selected Profile that cannot start, and a Mac whose Profiles are all
  unavailable, say why next to Start. `MirrorLaunchProfile` reads
  `revision`, `execution_mode`, `effective_execution_mode` and `has_advanced`.
- **Demo and fixture**: `MirrorDemoProfileStore` holds Profiles in memory and answers the four
  Profile commands with the revision test and the Unrestricted confirmation. The demo Host
  and the UI fixture use it, and both list `profile-edit-v1`. The connection fixture sends
  one `hostRunID` for its life, as a Host does.

## Decisions in this slice

- **"Start From" in the New Profile sheet.** The plan makes Duplicate the first choice when a
  Profile exists. The sheet starts as a copy of the selected Profile and offers the other
  Profiles and "Empty Profile" in one picker. A copy cannot change its agent.
- **After an unconfirmed save the next Save is a new request.** An add keeps its Profile ID,
  so the Mac stores one Profile. An update carries the revision that the read returned, so a
  first write that did arrive gives a conflict or a match, not a second change.
- **The form is locked while a save waits**, and the confirmation of the unrestricted mode
  sends the refused request again with the flag only. A confirmation is for the request that
  the Mac refused, not for what the form says later.
- **A cancelled command also asks for a new connection.** The plan names the timeout. A
  caller that leaves while its command is in flight has the same effect on the Host.
- **The shared launch model changes by additions only**, because the Mac client compiles it:
  the initializer, the property names and the clear-on-load behaviour stay.
- **No hint about the Mac for an old Host beyond one sentence.** Without the capability the
  present text stays and adds "To add one from this device, update Prowl on the Mac."

## Verification

- Unit (`make test-mirror-ios-unit`): `MirrorHostSessionTests` (order, a cancelled caller, a
  new connection after a timeout, a kept request ID), `MirrorProfileEditorTests` (repeat
  rules, new, copy, edit, Unrestricted, conflict, lost responses with and without a Host
  restart, a failed runtime read), `MirrorLaunchModelTests` on iOS and on the Mac (pinned
  Profile, failed load, new fields), `MirrorDemoHostTests`.
- UI (iPad simulator): `testNewProfileFromNewSessionIsSelectedAndKeepsTheMessage` types a
  message, opens the Profile menu, saves a copy, and checks the selection and the message.
  It attaches three screenshots.
- Not done: a run against a real Host on a device.

## Refs

PR: #1201 (stacked on #1199).
