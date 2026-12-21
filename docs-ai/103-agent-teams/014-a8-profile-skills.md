# 103.014 — A8: Bundled skills in Dedicated Homes

## Context

A profile with a Dedicated Home runs its agent with its own home (`CLAUDE_CONFIG_DIR` or
`CODEX_HOME` at `~/.prowl/agent-profiles/<UUID>`), so the agent does not read
`~/.claude/skills` or `~/.codex/skills`. `prowl skills install` linked the bundled skills only
into the user home and project folders. A member of a team that runs in such a home did not get
`prowl-cli`, and a copy that the person made by hand became stale after an app update.

## Plan

The [skills contract](../013-prowl-cli/contracts/skills.md) adds the Dedicated Homes to user
scope. The link points into the app bundle, as in the user home, so the loaded skill text changes
with the app version.

- **Which profiles.** The rule of the Dedicated Home files of
  [102.007](../102-config-sync-command/007-dedicated-home-files.md): `bindsDedicatedHome`, a name,
  and the runtime `claude` or `codex`. `ConfigSyncPaths.savedProfiles()` is now the one reader of
  `profile.json` for config sync and for skills. A `claude` profile goes with the `claude` target
  and a `codex` profile with the `codex` target. Without `--target`, every eligible profile is in
  scope; user target detection does not apply to profile homes.
- **`--profile <id|name>`.** Repeatable, user scope only. It changes only the named homes and not
  the user home. The resolution is an exact UUID, else an exact name, with the error codes of
  `prowl worktree` (`TARGET_NOT_FOUND`, `TARGET_NOT_UNIQUE` with `details.candidates[]`).
- **Stricter slots than in the user home.** Prowl never creates a home (`skipped`,
  `home_missing`) and never follows an unexpected link at `agent-profiles`, the home, or
  `<home>/skills`. In a slot, it replaces only a dangling link or a link to the same skill in
  another copy of the app (`<name>.app/Contents/Resources/skills/<id>`, the layout that
  `ProwlSkills.bundledForCLI` reads). Any other link or a real item is a conflict.
- **Conflict split.** Without `--profile`, a user home conflict still fails the whole command
  before any change. A profile problem does not: the profile is reported with a reason and a hint,
  and the exit code is 0. All slots of one profile are all or nothing. With `--profile`, any
  conflict fails the command and changes nothing.
- **Synced skills folder.** When `<home>/skills` is the managed link into
  `config/profiles/<UUID>/skills`, the bundled link goes into the sync repository. `install` adds
  the exact line `/profiles/<UUID>/skills/<id>` to `config/.git/info/exclude` first and then
  creates the link; `uninstall` removes the link and then exactly that line. The exclude writer of
  setup is now the shared `ConfigSyncLocalExclude`. A slot that Git tracks is a conflict, because
  an exclude line has no effect on it; the message says that its deletion syncs to other Macs.
  `install` also refuses a synced folder (`source_not_app`) when the bundled skill is not in an
  app bundle, for example with `PROWL_SKILLS_DIR`: a pull accepts only links into an app bundle,
  so such a link would not stay. A local skills folder accepts any source.
- **Pull and link warnings.** Before this change, a pull validated the portable skills folder and
  rejected any link in it: it removed the managed home link and reported
  `PROFILE_FILE_CONFLICT`. Each sync also reported the bundled link as `LINKED_CONTENT`. Both now
  accept a direct child of a synced skills folder that is a link into a Prowl app bundle and that
  has its exact exclude line. A move of a local skills folder into sync still rejects every link;
  only its message changed, and it now names `prowl skills uninstall --profile <name>`.
- **`list`.** Each skill has a `profiles` array (additive; the schema version stays
  `prowl.cli.skills.v1`). Its status adds `skipped` and `conflict` to the four link statuses,
  with a `reason`: `home_missing`, `home_unsafe`, `skills_unsafe`, `sync_unavailable`, `tracked`,
  `source_not_app`, or `occupied`.

Codex with `CODEX_HOME` still reads `$HOME/.agents/skills` (Codex 0.179.0,
`codex debug prompt-input`). A skill that is in a Codex profile home and in `~/.agents/skills` is
listed two times for that profile, as with the `codex` and `agents` targets in the user home.

## Verification

`SkillsProfileHomesTests` runs the executor over temporary data roots, homes, and a local bare
Git remote: local and absent skills folders, a synced folder with its exclude line and a sync
and pull that keep the link, a tracked slot, a missing home, foreign and unsafe links, a link of
another app copy, a dangling link, the conflict split with and without `--profile`, the
resolution of `--profile`, and the runtimes and bindings that are left out. The schema tests and
an integration test of the binary cover the new JSON fields and the text output.

## Follow-ups

- Trae (`TRAE_HOME`) is not verified, so a Trae profile gets no link.
- Other runtimes with a Dedicated Home have no skill target.
- A move of a local skills folder with skill links into sync is not seamless: the person runs
  `uninstall --profile`, moves, and installs again.
- Settings › Agent Skills still shows and changes the user home only.
