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
| Launch with only `config/` (a second Mac) | Same 5 profiles; no seeding; no file written |

The real data has no environment override and no Global custom command. Unit tests cover those.

## Review round 1 (2026-12-13)

| Finding | Change |
| --- | --- |
| A save could leave a part of an edit on disk | A save is refused before any write when it needs an unreadable file; a failed write or removal puts back the files of that save |
| An unreadable index blocked profile add and remove | The folders decide which profiles exist; the index is a hint and is skipped while unreadable |
| A rebuild of `global.local.json` dropped the values of a profile that was not loaded | Values with no loaded row stay in the file |
| A missing index replayed the old file over newer data | The migration runs only when no split file exists, or when its marker is present |
| An index that fails to read stopped the whole load | Only a confirmed missing index is "missing" |
| A local value followed a row ID through a rename on another Mac | The local file stores the variable name with the value; the join needs both |
| The manual promised a folder that is safe to share | The manual tells the user to look at commands and Extra Arguments first |

## Deviations from the plan

- Workflow disabled IDs and bind-mode overrides with a `repo:` key are local too. The plan
  named only the bindings.
- A file with no content is not created. A new install has `config/profiles/index.json` only.

## Refs

PR #1219
