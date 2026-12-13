# 101.002 — S1: Split Store and Migration

## Context

S1 of the [plan](000-plan.md): move Agent Profiles, Global custom commands and workflow
preferences out of `global.user.json` into `~/.prowl/config/`, and the data for one Mac into
`global.local.json`.

## Change

- `UserGlobalSettingsStore` (`App/Sources/Features/Settings/BusinessLogic/UserGlobalSettingsStore.swift`)
  composes `UserGlobalSettings` from the split files and writes only the changed files.
  `UserGlobalSettingsLayout.swift` in the same folder has the paths and the file models.
- `UserGlobalSettingsKey` uses the store. `UserGlobalSettings` and its call sites did not change.
- `SettingsFileStorage` has optional `list` and `remove` operations.
- `AgentProfileEnvironmentOverride.hasValue` marks a row with no value on this Mac;
  `AgentProfileEnvironmentPolicy.RowIssue.missingValue` keeps it out of the launch.
- `StrictSettingsRead` holds the missing-path check that `UserSettingsFile` and the store share.
- Tests: `App/Tests/UserGlobalSettingsStoreTests.swift`; the earlier settings tests read the
  stored value through a new store.

## Rehearsal with real data (2026-12-13)

A Debug build ran with `PROWL_DEBUG_DATA_DIRECTORY` set to a copy of a real `~/.prowl/`
(5 profiles, 24 workflow bindings of which 6 have a `repo:` scope, 2 bind-mode overrides).

| Check | Result |
| --- | --- |
| Profiles in `config/profiles/` against the old file | Equal, in the same order |
| Portable and `repo:` workflow preferences against the old file | Equal |
| Absolute paths in `config/` | None |
| Old file after the migration | Byte-identical |
| `prowl profiles update` of one profile | Wrote that `profile.json` only |
| Second launch, with the old file replaced | Old file ignored; no file written |
| Launch with only `config/` (a second Mac) | Same 5 profiles; no seeding; only `global.local.json` written |
| One launch with `config/` moved away, then back | No profile, no second migration, no seeding; then the 5 profiles again |

The rehearsal ran on the first implementation and again after the review. The real data has no
environment override and no Global custom command; unit tests cover those.

## Decisions that the review changed

A four-round review loop ran on PR #1219.

| First implementation | Problem | Now |
| --- | --- | --- |
| A save wrote what it could and threw for the rest; later, a save was all or nothing with a rollback | Swift Sharing keeps a refused change in the shared value, so one unreadable or locked file stopped every later save | No transaction and no rollback. Each file is stored by itself; a failure is reported one time and tried again |
| An unreadable index blocked profile add and remove | The index is the file that two Macs conflict on most | The folders decide which profiles exist; the index is an order hint |
| `global.local.json` was rebuilt from the loaded profiles | The values of a profile with conflict markers were dropped | Values with no loaded row stay in the file |
| A local value was keyed by row ID | A rename on another Mac gave the old secret to the new variable | The value is stored with the variable name; the join needs both |
| A missing `index.json` started the migration | The old file stays on disk, so a sync in progress replayed stale data over current files | `global.local.json` is the record of a complete migration; the migration creates only missing files |
| The manual called the folder safe to share | Command text and Extra Arguments are stored as typed | The manual tells the user to look at them first |

Also changed: `AgentProfilesFeature` trashes a Dedicated Home only when the removal was saved.

Known limit, not fixed by decision: when a profile file cannot be written or removed but
`global.local.json` can, a removal of that profile or of one of its rows removes the local
value first. After a restart before a later save succeeds, the row has no value. It needs a
locked profile file, a removal by the user, and that restart; the cost is a value that the user
removed on purpose.

## Deviations from the plan

- Workflow disabled IDs and bind-mode overrides with a `repo:` key are local too. The plan
  named only the bindings.
- A file with no content is not created, except the index and the local file. A new install
  has `config/profiles/index.json` and `global.local.json`.

## Refs

PR #1219
