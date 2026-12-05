# 099.003 — A1: Profile write layer and an editor without a copy

## Context

Finding F2 of [000-plan.md](000-plan.md). The Settings pane kept a copy of the whole
`UserGlobalSettings` and wrote the whole value back on each edit. The editor page kept a copy
of the whole Profile and sent the whole Profile on each change. A Profile written by another
writer (the CLI commands of B1, and through them the phone) would be lost on the next save of
the pane, and the same write replaced other settings changed in that time.

## Change

- `App/Sources/Domain/AgentProfile/AgentProfileWrites.swift` (new): the write layer.
  `UserGlobalSettings.addAgentProfile`, `updateAgentProfile(_:_:)` and `removeAgentProfile`
  change one Profile by ID. `updateAgentProfile` gives the stored value to the caller's
  closure, keeps the ID, trims the name, and keeps the stored name when the new name is blank
  (the rule of the old `sanitizedForPersistence`). `AgentProfile.changeRuntime(to:)` holds the
  runtime reset that the editor reducer had.
- `AgentProfilesFeature`: `State.settings` is `@Shared(.userGlobalSettings)`, not a copy. The
  `task` / `settingsLoaded` load, the whole-value `persist`, the `binding` case and the
  `settingsChanged` delegate (it had no reader) are removed. The enabled checkbox sends
  `setProfileEnabled(id, value)`.
- `AgentProfileEditorFeature`: `State` holds the same `@Shared` and the Profile ID.
  `State.profile` is computed: the getter reads the stored Profile, the setter writes through
  `updateAgentProfile`. A binding such as `\.profile.model` therefore reads the stored value
  and writes it back with one field changed, in one synchronous reducer step on the main
  actor. The `profileEdited` delegate is removed.
- Execution mode has its own action, `executionModeChanged`. With no copy there is nothing to
  revert, so the reducer asks before it stores unrestricted, and `confirmUnrestricted()`
  stores it. The `profile` setter never stores a new unrestricted mode, so a binding cannot
  go around the confirmation.
- No behaviour change for one writer. The defect of F2 is fixed.

Rule for later writers (B1): every writer runs on the main actor and reads and writes in one
synchronous step, and a writer that compares a revision does the comparison and the write in
the same `withLock`.

## Deviations from the plan

- **Name draft.** The plan keeps one local draft: a name that is empty while the person
  types. The stored name is also trimmed, so text with a space at an end is not the stored
  text. Without a draft the field would drop the space and the person could not type the next
  word. The page keeps the text of the last name edit together with the name that was stored
  for it, and shows the text while that name is still the stored one. A name from another
  writer replaces the text, also when the field was empty.
- **Environment policy.** The plan lists "environment policy" in the write layer.
  `AgentProfileEnvironmentPolicy` judges rows at launch time and does not change what is
  stored, and A1 has no writer that needs a storage rule for environment rows. The rule that a
  duplicate copies them on the Mac belongs to `profiles add` in B1.
- **Reorder.** A move stays one line in the reducer (`agentProfiles.move` inside `withLock`).
  `move(fromOffsets:toOffset:)` comes from SwiftUI, and the domain file does not import it.

## Verification

- `AgentProfileWritesTests`: add, update, blank name, fixed ID, remove.
- `AgentProfilesFeatureTests`: the list shows a Profile that another writer adds; a write from
  the list keeps a Profile, a field and a setting that other writers changed (F2).
- `AgentProfileEditorFeatureTests`: an edit changes one field; an open editor shows a change
  from another writer and the next edit keeps it; the name draft, also after a rename by
  another writer while the field is empty; unrestricted is stored only after confirmation,
  and not through a binding.
- Not done in this slice: a check of the editor in a running Debug app.

## Refs

PR: #1195 (stacked on #1194).
