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
  can start a session, the same add buttons show under "New Session". A read that fails
  shows its reason and "Try Again" in the step, because nothing else on that screen starts
  the read again. This step asks for `profiles runtimes` only when no Profile can start: that
  command makes the Mac look for every agent, and a New Session that opens meanwhile waits
  behind it in the queue.
- One-tap Add reads `profiles` first (from review). The button comes from a list that can be
  old: New Session on the same screen, the Mac or another device can have made a Profile for
  the agent since. An agent that has a Profile now gets no second one.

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
- UI: `testANewMacOffersTheFirstProfileOnTheEmptyAgentsScreen` uses a fixture Mac with no
  pane and no Profile whose first reads fail: the step shows the failure, "Try Again" loads
  it, and one tap adds the first Profile.
- Not done: a run against a real Host.

## Refs

PR: #1203 (stacked on #1202, the review follow-up of #1201).
