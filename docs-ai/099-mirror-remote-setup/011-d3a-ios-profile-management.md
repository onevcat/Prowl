# 099.011 — D3a: iOS Profile management page and the first Profile after pairing

## Context

Slice D3 of [000-plan.md](000-plan.md) needs D1 and D2. As with C1, it is delivered in two
parts: D3a (this record) is the Profile half on top of D1 ([008](008-d1-ios-profile-editor.md));
the project half follows D2. The plan's rules do not change.

## Change

- `MirrorHostProfilesModel`: reads `profiles` and `profiles runtimes` of one Mac. It names the
  agents that are installed and have no Profile, and adds a Profile for one of them with the
  defaults of the agent (`profiles add` through `MirrorSetupChannel.write`, with the repeat
  rules of D1). An add that the Mac does not confirm reloads the list and says so; the
  person taps again.
- `MirrorHostProfilesView`: the management page. The Profiles of the Mac (a tap opens the
  editor of D1), "Add <agent>" for each agent without a Profile, and "New Profile…".
- `MirrorProfilesSection` in Settings: one row for each Host entry, reached like the per-Mac
  notification page. A row opens the page when the entry is connected and the Host lists
  `profile-edit-v1`; otherwise it says "Not connected" or "Update Prowl on the Mac".
- `MirrorMissingProfileStep` on the empty Agents screen: when the Mac has no Profile that
  can start a session, the same add buttons show under "New Session".

## Decisions in this slice

- **One row for each Host entry, not for each Mac.** The notification page groups entries by
  the Mac's ID. An entry paired with an older version has no such ID, and the page needs the
  connection of one entry, so the section lists the entries.
- **One-tap Add makes a Profile named after the agent**, with no model, effort or mode. It is
  the Profile that Prowl seeds on the Mac at first launch.
- **The first-steps buttons show only for the Profile step.** The project step ("Add
  Project") is the project half of D3.

## Verification

- Unit: `MirrorHostProfilesTests` (missing agents, one-tap add, a Mac without Profiles, a
  failed load, an add that is not confirmed).
- UI (iPad simulator): `testSettingsListsTheProfilesOfAMacAndAddsOneForAnInstalledAgent`
  opens Settings → Agent Profiles → the Mac, taps "Add Claude Code" and sees the new row. It
  attaches three screenshots.
- Not done: the empty Agents screen with the buttons has no UI test (the fixture Mac always
  has a pane), and no run against a real Host.

## Refs

PR: #1203 (stacked on #1202, the review follow-up of #1201).
