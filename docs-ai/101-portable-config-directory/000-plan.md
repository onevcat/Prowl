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
uses `UserGlobalSettingsStore`, which composes `UserGlobalSettings` from the split files on load
and decomposes it on save. `UserGlobalSettings` and its about 30 call sites stay as they are.

One principle: **each file is valid without the others, and is stored by itself.** There is no
transaction and no rollback across files. Swift Sharing keeps a change that was not stored in
the shared value, so each later save contains it again; a transaction would let one file stop
every later save.

| Rule | Detail |
| --- | --- |
| Changed files only | A save writes a file only when its content differs from the last load or save. An edit to one profile does not rewrite a file that a pull changed |
| Delete what you loaded | A profile folder is removed only for a profile that the store loaded. Other files in that folder stay |
| Unreadable files stay | A file that does not decode (for example, Git conflict markers) is skipped, never written and never removed. This keeps the 080 guarantee. A profile without a name counts as unreadable |
| Failures are local | A file that cannot be read, written or removed stops only its own change. The failure is reported one time and tried again with each save |
| Folders decide | The profile folders decide which profiles exist. `index.json` gives the order only: a profile not in it goes to the end, and an unreadable index does not stop a profile edit |
| Seeding marker is portable | `did_seed` is in `index.json`. Without a readable index the store does not seed |
| Values are local | `profile.json` keeps each override's ID and name. The value is in `global.local.json`, stored with the variable name: a row that another Mac renamed does not get the value of its old name |
| Missing value | An override with no local value has `hasValue == false`. `AgentProfileEnvironmentPolicy` reports `missingValue`: the row is not applied at launch and the editor shows a warning |
| Unmatched values stay | A local value whose profile or row was not loaded stays in the file, until the user removes that profile on this Mac |

`SettingsFileStorage` gets optional `list` and `remove` operations. Files keep owner-only
permissions and atomic writes.

### Migration

`global.local.json` is the record that this Mac finished the migration. It is not in the
portable folder, and the migration always writes it, as the last file. The migration runs only
when it is absent. It reads `global.user.json` (then `global.onevcat.json`) with the 080 rules
and creates only the files that are missing: a file that is there stays as it is. The source
file is not changed or removed. A symlinked `global.user.json` migrates by content.

A state in the portable folder is never a reason to migrate. The old file stays on disk for a
long time, and a sync tool can remove the index or the whole folder for a moment: the store
then loads what is there, does not seed, and makes the index again with the next save.

User workflows move from `~/.prowl/workflows/` to `~/.prowl/config/workflows/` (S2):

- A real directory is renamed, and `~/.prowl/workflows` becomes a symlink to the new location.
  Old paths, scripts and older app versions continue to work.
- If `~/.prowl/workflows` is a symlink already, `config/workflows` becomes a symlink to the
  same target.
- If the move fails, Prowl continues to use the legacy path.

### Slices

| Slice | Content |
| --- | --- |
| S1 | Store, split files, `global.local.json`, migration, tests; `docs/` paths for profiles and commands |
| S2 | Workflow folder move, Shared and CLI paths, tests; `docs/` and `skills/prowl-workflow` paths |
| S3 | A user guide in `docs/` with the Git checklist and the limits (values to enter on each Mac) |
| Reload | Follow external changes while the app runs — see [004-reload-on-external-change.md](004-reload-on-external-change.md) |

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

- A profile removed on another Mac leaves its Dedicated Home, with credentials, in
  `~/.prowl/agent-profiles/` on this Mac. Cleanup is not designed.
- Per-repository profile memory needs a repository key that is the same on every Mac (for
  example, the remote URL). The path hash used by `~/.prowl/repo/` is not.

## Amendments

- Updated 2026-12-13: S1 implemented, rehearsed with real data and reviewed; the design above includes the decisions that the review changed — see [002-s1-split-store.md](002-s1-split-store.md)
- Updated 2026-12-13: S2 implemented — see [003-s2-workflows-folder.md](003-s2-workflows-folder.md)
- Updated 2026-12-13: the app follows external changes; "restart after a pull" is no longer a limit — see [004-reload-on-external-change.md](004-reload-on-external-change.md)
- Updated 2026-12-13: the Settings pages show the files that Prowl cannot read or write — see [005-problem-files-notice.md](005-problem-files-notice.md)
- Updated 2026-12-13: S3, the user guide, is `docs/components/sync-settings.md`
