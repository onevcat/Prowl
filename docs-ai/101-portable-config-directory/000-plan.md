# 101 — Portable Config Directory: Plan

| | |
| --- | --- |
| **Status** | Planned |
| **Anchor date** | 2026-12-13 |
| **Primary PRs** | #1219 (S1) |
| **Related** | [053-agent-profiles](../053-agent-profiles/000-plan.md), [063-agent-workflows](../063-agent-workflows/000-plan.md), [080-neutral-user-settings](../080-neutral-user-settings/000-plan.md), `docs/concepts.md` |

## Background

`~/.prowl/` mixes data that a user wants on every Mac with data that is valid on one Mac only.
Two files hold both kinds:

- `global.user.json` holds Agent Profiles, Global custom commands and workflow preferences
  (portable), together with environment override values and workflow bindings that have a
  `repo:<absolute path>` scope (not portable).
- `settings.json` holds app preferences (portable), together with repository roots and
  per-path repository settings (not portable).

A user who wants a backup or a second Mac must copy single files by hand, and must make sure
that no API key goes with them. Planned work makes this worse: Agent Profiles will get
instructions, skills and memory, and agents will change the memory. That data needs a Git
history and a merge-friendly shape.

## Goals

- One folder, `~/.prowl/config/`, holds all portable user data. A user can back up this
  folder, put it in Git, or sync it with a file-sync tool. Nothing else is necessary.
- Each file is fully portable or fully local. No file mixes the two kinds.
- No secret is in the folder by default.
- The folder merges well: one Agent Profile per folder, no shared array that two Macs edit.
- Migration keeps the old files, as 080 does.
- The in-memory model and the `@Shared(.userGlobalSettings)` call sites do not change.

### Non-goals

- A sync service, a sync UI, or Git operations by Prowl. The user selects the transport.
- App preferences (`settings.json`), SSH hosts (`hosts.json`) and repository data. They stay
  where they are. App preferences and hosts can move in a later amendment.
- Live reload after an external change. Start Prowl again after a pull (see Open questions).
- Profile instructions, skills and memory. This entry reserves their paths only.
- Removal of stale `~/.prowl/repo/` folders.

## Design / Approach

### Layout

```text
~/.prowl/
  config/                          # portable
    profiles/
      index.json                   # { did_seed, order: [profile id] }
      <profile UUID>/
        profile.json               # one AgentProfile, without environment values
        instructions.md            # reserved
        memory/                    # reserved
        skills/                    # reserved
    commands.json                  # Global custom commands
    workflow-preferences.json      # disabled IDs, bind modes, bundle/user bindings
    workflows/*.pwlworkflow        # user workflows
    skills/                        # reserved: shared skill library
  global.local.json                # machine-local remainder (0600)
  agent-profiles/<UUID>/           # Dedicated Homes: unchanged, local
  (all other files: unchanged, local)
```

`global.local.json` holds the environment override values, keyed by profile ID and override
ID, and the workflow preferences whose key or scope starts with `repo:` (bindings, disabled
IDs and bind-mode overrides). Such a key contains an absolute repository path.

### Persistence

`UserGlobalSettingsKey` (`App/Sources/Features/Settings/BusinessLogic/UserGlobalSettingsKey.swift`)
stops using one `UserSettingsFile`. A new store composes `UserGlobalSettings` from the split
files on load and decomposes it on save. `UserGlobalSettings` and its about 30 call sites stay
as they are. `ProwlPaths` supplies the new URLs.

Rules for the store:

- **Changed files only.** The store keeps the last loaded or saved content of each file and
  writes a file only when its content changes. An edit to one profile does not rewrite a file
  that a pull changed.
- **Delete what you loaded.** The store removes a profile folder only when that profile was in
  the last loaded state. It removes `profile.json` and then the folder if it is empty.
- **One bad file does not stop the others.** A `profile.json` that does not decode (for
  example, Git conflict markers) is reported and skipped. The store never writes or deletes
  that folder. The same rule applies to `commands.json`, `workflow-preferences.json` and
  `global.local.json`. This keeps the 080 guarantee that Prowl never replaces unreadable
  configuration with defaults.
- **Each file is valid without the others, and is stored by itself.** A file that cannot be
  read, written or removed stops only its own change; the other files are stored. There is no
  transaction and no rollback across files: Swift Sharing keeps a change that was not stored in
  the shared value, so each later save contains it again, and a transaction would let one file
  stop every later save. Each partial result is a valid state: a row without its value is
  `missingValue`, a value without its profile is a retained value, and the index is a hint.
- **A change that was not stored is reported one time**, and tried again with each save.
- **The folders decide which profiles exist.** The index is not a dependency of a profile
  edit: with an unreadable index, add, edit and remove work, and only the new order is not saved.
- **Unmatched local values stay.** A value in `global.local.json` whose profile or row was not
  loaded (a sync in progress, a profile file with conflict markers) stays in the file, until
  the user removes that profile on this Mac.
- **A local value belongs to a row ID and a variable name.** A row that another Mac renamed
  does not get the value that this Mac has for the old name. A new value for that row retires
  the old one.
- **A profile without a name is not loaded.** The settings model drops it, so the store skips
  its file as unreadable before it joins the local values.
- **Order is a hint.** `index.json` lists profile IDs in menu order. A profile that is not in
  the list goes to the end, sorted by name. An ID without a folder is ignored. Two Macs that
  each add a profile do not break the list.
- **Seeding marker is portable.** `did_seed` is in `index.json`, so a second Mac that receives
  the folder does not seed duplicate profiles.
- **Unknown files stay.** The store ignores files that it does not know in a profile folder.
- **Environment values are local.** `profile.json` keeps each override's ID and name. The
  value comes from `global.local.json`. An override with no local value has `hasValue == false`:
  `AgentProfileEnvironmentPolicy` reports it as `missingValue`, so it is not applied at launch
  and the profile editor shows a warning. An empty string is not a substitute: it would hide a
  variable that the user's own environment sets.
- **A failed save puts the files back.** Callers drop their change when a save fails, so the
  store restores the files that it wrote in that save.
- `SettingsFileStorage` gets optional `list` and `remove` operations. A storage without `list`
  knows only the profiles in the index.
- Files keep owner-only permissions and atomic writes through the existing
  `settingsFileStorage` dependency.

### Migration

`global.local.json` is the record that this Mac finished the migration. It is not in the
portable folder, and the migration always writes it, as the last file. The migration runs
only when it is absent. It reads `global.user.json` (then `global.onevcat.json`) with the 080
rules and fills only the files that are missing, with an exclusive creation: a file that is
there (from a run that did not finish, from a sync, from the user), or that appears at that
moment, stays as it is. The source file is not changed or removed.
A symlinked `global.user.json` migrates by content; the link target becomes a stale snapshot.

A state in the portable folder is not a reason to migrate. The old file stays on disk for a
long time, and a sync tool can remove the index or the whole folder for a moment: the store
then loads what is there, does not seed, and makes the index again with the next save.

User workflows move from `~/.prowl/workflows/` to `~/.prowl/config/workflows/`:

- A real directory is renamed, and `~/.prowl/workflows` becomes a symlink to the new location.
  Old paths, scripts and older app versions continue to work.
- If `~/.prowl/workflows` is a symlink already, `config/workflows` becomes a symlink to the
  same target.
- If the move fails, Prowl continues to use the legacy path.

`WorkflowSources.userDirectory(home:)` in `Shared/Sources/ProwlCLIShared/WorkflowDiscovery.swift`
returns the new path when it exists, and the scope inference in
`CLI/Sources/prowl/Workflow/WorkflowCommandExecutor.swift` accepts both paths.

### Slices

| Slice | Content |
| --- | --- |
| S1 | Store, split files, `global.local.json`, migration, tests; `docs/` paths for profiles and commands |
| S2 | Workflow folder move, Shared and CLI paths, tests; `docs/` and `skills/prowl-workflow` paths |
| S3 | A user guide in `docs/` with the Git checklist and the limits (restart after pull, values to enter on each Mac) |

## Alternatives & decisions

- **Dedicated folder, not an allow-list `.gitignore` in `~/.prowl/`.** iCloud Drive and
  Syncthing have no ignore file that Prowl controls, so a user of those tools would sync the
  Dedicated Homes with their credentials.
- **Extend `AgentProfile`, not a separate role entity.** The profile is the reusable agent
  identity; a Dedicated Home gives native injection of instructions and skills. A profile
  folder is the natural place for that data.
- **Keep the aggregate model.** Splitting `@Shared` keys per file would touch every reducer
  for no user benefit.
- **All environment values local in v1.** A value that is not a secret (a base URL) must be
  typed on each Mac. A per-row "sync this value" switch can come later. The safe default wins.
- **UUID folder names.** Workflow bindings and Dedicated Homes use the UUID. A readable slug
  would need a rename when the user renames the profile.
- **Symlink for the old workflows path, not two user sources.** Two sources would add a
  permanent shadowing rule to discovery.
- **No destructive migration.** As in 080, the old file is the recovery source.

## Open questions

- Prowl has no file watcher for these files. A running app shows pulled changes only after a
  restart. Changed-files-only writes keep the pulled files intact in the meantime.
- A profile removed on another Mac leaves its Dedicated Home, with credentials, in
  `~/.prowl/agent-profiles/` on this Mac. Cleanup is not designed.
- Per-repository profile memory needs a repository key that is the same on every Mac (for
  example, the remote URL). The path hash used by `~/.prowl/repo/` is not.

## Amendments

- Updated 2026-12-13: S1 implemented and rehearsed with real data — see [002-s1-split-store.md](002-s1-split-store.md)
- Updated 2026-12-13: review round 1 — all-or-nothing saves, index as a hint, retained and name-bound local values, migration only without split files; the design text above is corrected — see [002-s1-split-store.md](002-s1-split-store.md)
- Updated 2026-12-13: review round 2 — per-file refusal in place of all-or-nothing saves, the local file as the migration record, fill-only migration; the design text above is corrected — see [002-s1-split-store.md](002-s1-split-store.md)
- Updated 2026-12-13: review round 3 — no rollback: each file is stored by itself, failures are reported one time and tried again; exclusive creation in the migration — see [002-s1-split-store.md](002-s1-split-store.md)
