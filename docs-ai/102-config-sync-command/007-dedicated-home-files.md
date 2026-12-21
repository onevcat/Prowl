# 102.007 — Sync instructions and skills for Dedicated Homes

## Context

[101](../101-portable-config-directory/000-plan.md) reserves space under each portable
profile. A Dedicated Home still lives at `agent-profiles/<UUID>/`. The launch planner
derives that path from the ID, and provisioning rejects a symlink at its leaf. The
folder holds account state and must stay local. Its native instruction file and user
skills are also local today. A second Mac gets the preset without either of these.

## Plan

- In connected Settings › Sync, offer a confirmed move for each item of a saved
  Dedicated Home. Start with the two verified layouts, Codex (`AGENTS.md`) and Claude
  Code (`CLAUDE.md`), each with `skills/`. Never infer files for other runtimes.
- A real item in `config/profiles/<UUID>/` is the portable choice. An absent source
  starts empty. A tracked `skills/.gitignore` can represent an empty folder and keep
  Codex's generated `.system/` out of Git. Use the native name so that manual edits,
  Git history and conflicts all refer to the same file. The link lives in the local
  home. Git never has to follow it.
- Run moves under the shared sync lock. Recheck the connection, Git operation,
  profile identity, runtime, binding and filesystem types. Reject foreign links,
  nested repositories and unexpected item types. Use a same-volume exclusive rename
  and restore the source on failure without replacing a concurrent edit.
- Apply links after real setup and successful pulls, including automatic sync, in
  the shared backend. Status, previews and push-only runs do not change homes.
  Use the UUID and fixed leaf names only. A pull can install a link, never import
  a local item into the repository. Preserve collisions and report them through
  sync warnings. An empty or system-only skills folder can be set aside locally.
  A later pull retries. A managed link already in place needs no update.
- Disconnect leaves files and links in place, consistent with the existing contract.
  Profile removal keeps extra files as in 101. Replacing a config tree changes
  what existing links see. Git conflicts can be visible through links until resolved.
  Only use a trusted private repository. Skill scripts and instructions influence
  agent behavior. The findings scan is a safeguard, not a guarantee.

## Alternatives and verification

Moving the home would include credentials and break the launch and trash boundaries.
Copying the files on each sync would require another merge policy. Native links keep
one editable copy and reuse the existing scanner, conflict handling and file watch.

Test with local bare Git remotes, two independent roots, real and preview transfers,
pre-existing home data, invalid paths and token findings. Check runtime discovery
with a disposable home and test the Settings confirmation and refresh in the reducer.

## Implementation (2026-12-18)

`Shared/Sources/ProwlCLIShared/ConfigSync/ConfigSyncProfileFiles.swift` reads the saved
profile identity and binding. `ConfigSync.moveProfileFile` checks the current choice
again under the lock. `GitConfigSyncSetup` and `GitConfigSyncTransfer` apply links.
`PROFILE_FILE_CONFLICT` reports a local problem without failing the Git operation.
Status checks the links without changing them. If a portable leaf disappears while
the profile remains bound, a pull removes its exact dangling link.

`SyncSettingsFeature` asks before each move. `SyncSettingsView` shows **Show in
Finder** for the portable item. No new CLI switch or profile schema is needed.
The supported transport is Prowl's Git sync. A manual checkout by another tool
cannot provision a new home by itself.

A local bare repository and two data roots cover setup, manual and automatic pulls,
edits in both directions, local collisions, rollback, unsafe links and the existing
findings scan. With the links created by the Debug CLI on a fresh root, Codex CLI
0.178.0 included the instruction and test skill in `debug prompt-input`. Claude Code
2.1.349 sent both markers to a loopback Messages endpoint. Both markers were absent
with empty control homes. The config tree stayed clean after both runtime probes.

## Profile list and file status (2026-12-18)

The first page follows the Agent Profiles order and opens a detail page by UUID.
The detail checks the local entry and the portable target separately. A link
is evidence of a filesystem relationship only. Inspecting it runs no agent or MCP
server. This distinction is also useful in the [OAR inventory model](https://github.com/botiverse/oar/blob/main/docs/spec/inventory.md).

Changing the runtime keeps the ID. The previous instruction file can still be
in Git and linked locally. Its row stays visible but cannot start a move or
install a link on another Mac. Both runtimes use the same skills folder.
A Claude Code to Codex switch exposed generated system skills to Git. New
skills folders now exclude `.system/` for either starting runtime.

## Bundled skill links (2026-12-22)

[103.014](../103-agent-teams/014-a8-profile-skills.md) lets `prowl skills install` put a
bundled skill link into a synced skills folder, with the exact line
`/profiles/<UUID>/skills/<id>` in `.git/info/exclude`. A pull and the link warnings accept such a
link only as a direct child of the skills folder with an absolute destination in a real Prowl app
outside the data root (bundle id `com.onevcat.prowl` or `com.onevcat.prowl.*`), with its exact
line, and that Git really ignores. A commit stops with `SKILL_LINK_NOT_IGNORED` when Git would
store such a link. A move into sync still rejects every link.
