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

The rehearsal ran again after review round 3, with the same results for the first five rows.
A launch with only `config/` now also writes `global.local.json`. One more check: with
`config/` moved away for one launch, the app showed no profile, did not migrate again and did
not seed; with the folder back, the 5 profiles were there again.

## Review round 1 (2026-12-13)

| Finding | Change |
| --- | --- |
| A save could leave a part of an edit on disk | A failed write or removal puts back the files of that save (the refusal rule of this round was replaced in round 2) |
| An unreadable index blocked profile add and remove | The folders decide which profiles exist; the index is a hint and is skipped while unreadable |
| A rebuild of `global.local.json` dropped the values of a profile that was not loaded | Values with no loaded row stay in the file |
| A missing index replayed the old file over newer data | A missing index is not a reason to migrate (the marker of this round was replaced in round 2) |
| An index that fails to read stopped the whole load | Only a confirmed missing index is "missing" |
| A local value followed a row ID through a rename on another Mac | The local file stores the variable name with the value; the join needs both |
| The manual promised a folder that is safe to share | The manual tells the user to look at commands and Extra Arguments first |

## Review round 2 (2026-12-13)

| Finding | Change |
| --- | --- |
| One refused edit stopped every later save: the shared value keeps the refused change | Round 1 made a save all or nothing; that is replaced. A file that cannot be read stops only its own changes, and the refusal is reported one time. A failed write still restores the files of that save |
| The migration marker was in the synced folder, and a Mac with no local data had no record of the migration | No marker. `global.local.json` is always written, last, and is the record. The migration fills only missing files |
| A profile with a blank name lost its local values | The store skips it as unreadable before the join |
| A replaced value came back when its row was removed | A new value retires the retained value of that row |
| A removal that was not saved could trash the Dedicated Home | `AgentProfilesFeature` trashes only when the save has no error |

## Review round 3 (2026-12-13)

| Finding | Change |
| --- | --- |
| A file that cannot be written (for example, locked in Finder) still stopped the later saves of other files, through the rollback | No rollback. Each file is stored by itself; a failure is reported one time and tried again with each save |
| The rollback restored normalized content, not the original bytes | Gone with the rollback |
| The migration could replace a file that appeared after the missing check | The migration uses the exclusive `create` of the storage |

The design after three rounds: no state across files must hold for the data to be valid. The
earlier rounds tried a transaction (round 1) and a partial one (round 2); both failed because
the caller cannot take back a change from the shared value.

## Review round 4 (2026-12-13)

| Finding | Decision |
| --- | --- |
| A failed creation in the migration counted as "another writer made the file" also when the file could not be read | Fixed: only a destination that can be read counts; otherwise the load fails and the migration runs again |
| When a profile file cannot be written or removed but the local file can, a removal of that profile or of a row removes the local value; after a restart the row has no value | Not fixed, by decision: it needs a locked profile file, a removal by the user, and a restart before the next save. The cost is a value that the user removed on purpose and must type again |

## Deviations from the plan

- Workflow disabled IDs and bind-mode overrides with a `repo:` key are local too. The plan
  named only the bindings.
- A file with no content is not created, except the index and the local file. A new install
  has `config/profiles/index.json` and `global.local.json`.

## Refs

PR #1219
