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
  and the exit code is 0. With `--profile`, any conflict fails the command and changes nothing.
  For `install`, all slots of one profile are all or nothing.
- **`uninstall` keeps what is not a link of Prowl.** A real file or folder, a foreign link, or a
  tracked copy in one slot does not stop the removal of the other links: it stays and its result
  says why. Its exclude line stays too, because the next sync could push the item without it. A
  missing home has nothing to remove. An unsafe home or skills folder is still a conflict.
- **Synced skills folder.** When `<home>/skills` is the managed link into
  `config/profiles/<UUID>/skills`, the bundled link goes into the sync repository. `install` adds
  the exact line `/profiles/<UUID>/skills/<id>` to `config/.git/info/exclude` first and then
  creates the link; `uninstall` removes the link and then exactly that line. The exclude writer of
  setup is now the shared `ConfigSyncLocalExclude`. A slot that Git tracks is a conflict, because
  an exclude line has no effect on it; the message says that its deletion syncs to other Macs.
  `install` also refuses a synced folder (`source_not_app`) when the bundled skill does not pass
  the Prowl app rule below, for example with `PROWL_SKILLS_DIR`: a pull would not keep such a
  link. A local skills folder accepts any source. The portable `skills` must be a real folder
  (lstat): a link there, which Git can deliver, is `skills_unsafe`, so install and uninstall never
  change a folder outside the repository.
- **Ignored, not only excluded.** An exact exclude line does not prove that Git ignores a path: a
  `!` rule in a `.gitignore` wins, and a tracked path is never ignored. Before any link of the
  batch is written, `install` adds the missing lines, asks Git about every slot in one
  `git check-ignore --stdin -z --verbose --non-matching` call (each record is read; the exit code
  is 0 as soon as one path is ignored), and removes the lines that it added. A slot that Git would
  store is `not_ignored`. Before each commit, a sync checks every link that has an exact exclude
  line in the same way and stops with `SKILL_LINK_NOT_IGNORED` when Git would store one, so a
  path of this Mac is never pushed.
- **The Prowl app rule.** One function, `ProwlSkills.isProwlAppSkill`, decides the install source,
  the replacement and removal of a link to another app copy, and the links that a sync keeps. The
  path is absolute; its real path (all links resolved) exists and is outside the data root, which
  holds `config/`; it is `<name>.app/Contents/Resources/skills/<id>`; and that `.app` has a
  `Contents/Info.plist` with `CFBundleIdentifier` `com.onevcat.prowl` or `com.onevcat.prowl.*`
  (Debug `com.onevcat.prowl.debug`, acceptance copies `com.onevcat.prowl.acceptance.*`). A plain
  `Foo.app/Contents/Resources/skills/<id>` folder is a foreign link: it is a conflict, and it is
  not replaced or removed.
- **Pull and link warnings.** Before this change, a pull validated the portable skills folder and
  rejected any link in it: it removed the managed home link and reported
  `PROFILE_FILE_CONFLICT`. Each sync also reported the bundled link as `LINKED_CONTENT`. Both now
  accept a link only when it is a direct child `profiles/<UUID>/skills/<id>`, its destination as
  written is absolute and passes the Prowl app rule, it has its exact exclude line, and Git really
  ignores it (one `git check-ignore` call per pull or status for all such links; unknown fails).
  So content of the sync repository cannot pass: a relative link, or a link into a fake `.app`
  that another Mac committed, makes the folder unsafe as before. A dangling link is kept too, so
  that moving the app does not make a pull hide the synced skills of the profile, when its absolute
  destination has no `..`, has the app skill shape outside the data root, and its deepest existing
  entry resolves outside the data root (`ProwlSkills.isDanglingAppSkill`); it cannot load content,
  and `prowl skills install` replaces it. A move of a local skills folder
  into sync still rejects every link; only its message changed, and it now names
  `prowl skills uninstall --profile <UUID>`. Each hint that gives a command names the profile by
  its UUID; the name is only description text, because names can repeat and a shell reads quotes
  or `$`. A slot link that resolves to this app but is not the exact absolute path (for example a
  relative link made by hand) is written again as the absolute link, because a sync keeps only that
  form.
- **`list`.** Each skill has a `profiles` array (additive; the schema version stays
  `prowl.cli.skills.v1`). Its status adds `skipped` and `conflict` to the four link statuses,
  with a `reason`: `home_missing`, `home_unsafe`, `skills_unsafe`, `sync_unavailable`, `tracked`,
  `source_not_app`, `not_ignored`, or `occupied`.

**An older app on the same Mac.** An app from before this change (checked against the code of
`origin/main` at caaf1eae1) rejects every link in a synced skills folder. Its next pull removes
the managed `skills` link of the home and reports `PROFILE_FILE_CONFLICT`; each later pull reports
it again and does not link the folder again. No data is lost: the skills folder and the bundled
links stay in `config/profiles/<UUID>/skills`, and the exclude lines keep the links out of Git.
Because the home link is already gone, `prowl skills uninstall --profile <id>` no longer finds
the links: run it before you switch to the older app. After the switch, delete the `<skill>`
links in `config/profiles/<UUID>/skills` by hand (and a `skills` folder that a later `install`
made in the home), then sync again; the next pull links the folder again. A pull of this version
also links the folder again by itself, because it accepts the links.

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
