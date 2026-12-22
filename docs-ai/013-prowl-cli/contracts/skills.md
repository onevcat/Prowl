# `prowl skills` Contract

## Status

Current version: `prowl.cli.skills.v1`.

`skills` manages the agent skills bundled inside the Prowl app: it links them into agent skill
folders so every runtime reads the version that matches the installed app. The whole command
group is **local-only**: it never opens the CLI socket, never launches or contacts a running
app, and works with Prowl closed. Every response uses `command: "skills"` and one closed
`data` object discriminated by `action`.

## Input

```bash
prowl skills list [--json]
prowl skills install [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]... [--json]
prowl skills uninstall [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]... [--json]
prowl skills path <skill> [--json]
```

### Bundle resolution

- `PROWL_SKILLS_DIR`, when set, is a skills root (`<dir>/<id>/SKILL.md`) and wins. A present but
  invalid value fails with `BUNDLE_NOT_FOUND`; it never falls back to the app bundle.
- Otherwise the CLI resolves its own executable — following symlinks such as
  `/usr/local/bin/prowl` — to `Prowl.app/Contents/Resources/prowl-cli/prowl` and reads the
  sibling `Contents/Resources/skills/`. A CLI that is not inside an app bundle fails with
  `BUNDLE_NOT_FOUND`; a skill with malformed frontmatter fails with `INVALID_SKILL_FRONTMATTER`.
- Skill ids are bundled directory names, enumerated in stable id order. `audience` is `user`
  (installable) or `workflow` (materialized by workflow runs, never installed).

### Targets

| id | User directory | Project directory | Read by |
| --- | --- | --- | --- |
| `claude` | `~/.claude/skills` | `<root>/.claude/skills` | Claude Code |
| `codex` | `~/.codex/skills` | `<root>/.codex/skills` | Codex |
| `agents` | `~/.agents/skills` | `<root>/.agents/skills` | Codex, Gemini CLI, Cursor Agent, OpenCode, Copilot CLI, Kimi CLI, Droid, Amp, Qoder CLI, Pi, Oh My Pi, Grok Build, Devin |
| `devin` | `~/.config/devin/skills` | `<root>/.devin/skills` | Devin |

A target is **detected** when the parent of its skills directory (`~/.claude`, `~/.codex`,
`~/.agents`, `~/.config/devin`, or the corresponding project directory) exists as a directory. `--target` is
repeatable and accepts only the ids above; any other id fails with `TARGET_NOT_FOUND` before
any change. An explicit `--target` selects exactly those targets and `install` creates their
skills directory when it is missing, detected or not. `uninstall` never creates directories.

### Scope and roots

- `--scope` defaults to `user`. The user root is `$HOME` (an explicit `HOME` override is
  honored so verification can use a temporary home).
- `--scope project` acts on a repository. The root is the nearest ancestor (including the
  start itself) that contains a `.git` entry — a directory or, for a worktree, a file — of
  `--path <dir>` when given, otherwise of the current directory. `--path` requires
  `--scope project` (`INVALID_ARGUMENT`); a missing path is `PATH_NOT_FOUND`, a non-directory
  is `PATH_NOT_DIRECTORY`, and a start point outside any Git repository is `PATH_NOT_FOUND`.
  Prowl never reads or edits Git state.
- Project-scope links stay inside the repository. If a target's parent directory
  (`<root>/.codex`) or skills directory (`<root>/.codex/skills`) exists and resolves outside
  the canonical root — for example a committed symlink to a shared folder — every command that
  would use it fails with `INSTALL_CONFLICT` before any change. User scope deliberately follows
  such symlinks because synced `~/.claude/skills`-style setups are supported.
- `list` reports user scope only.

### Dedicated Homes of profiles

User scope also covers the Dedicated Homes of profiles ([103.014](../../103-agent-teams/014-a8-profile-skills.md)).

- A profile is **eligible** when its `config/profiles/<UUID>/profile.json` has
  `bindsDedicatedHome: true`, a name that is not empty, and the runtime `claude` or `codex`.
  This is the rule of the Dedicated Home files of config sync. Other runtimes and profiles
  without a Dedicated Home are not listed and not changed.
- The data root is `~/.prowl` (a Debug CLI reads an absolute `PROWL_DEBUG_DATA_DIRECTORY`
  first, as the Debug app does). The home is `<root>/agent-profiles/<UUID>` and the link slot is
  `<home>/skills/<skill id>` → the bundled skill directory, the same source as the user home.
- A `claude` profile is in scope when the `claude` target is selected, a `codex` profile when
  the `codex` target is selected. Without `--target`, every eligible profile is in scope; this
  does not depend on the detection of user targets. A bare `install` with no detected user
  target but with an eligible profile changes only the profiles.
- `--profile <id|name>` is repeatable and changes only the named homes; the user home is not
  touched. A reference is an exact UUID (any case), else an exact name. No match is
  `TARGET_NOT_FOUND`; more than one name match is `TARGET_NOT_UNIQUE` with
  `error.details.candidates[]` (`id`, `name`, `runtime`). A named profile that is not eligible is
  `INVALID_ARGUMENT`. `--profile` with `--scope project` is `INVALID_ARGUMENT`, and so is a
  `--target` set that does not select the runtime of a named profile.

A hint in a message that gives a command names the profile by its UUID
(`prowl skills uninstall --profile <UUID>`): names can repeat, and a shell would read quotes or `$`
in a name. The name is only description text.

Each profile is checked in this order before any change:

1. `agent-profiles` or the home is missing → `skipped` with reason `home_missing`; for
   `uninstall`, every slot is `not_installed`, because there is nothing to remove. Prowl never
   creates a home; the first launch of the profile does. `agent-profiles` or the home is a link or
   not a folder → `conflict`, reason `home_unsafe`.
2. `<home>/skills` absent → the command creates the folder. A real folder → local skills. A link
   whose destination is exactly `<root>/config/profiles/<UUID>/skills` (the managed link of
   [102.007](../../102-config-sync-command/007-dedicated-home-files.md)), where
   `config/profiles/<UUID>/skills` is a real folder (not a link; Git can deliver a link there) →
   **synced** skills. Any other link or a file → `conflict`, reason `skills_unsafe`. Prowl never
   follows it.
3. In a synced folder, a slot that the sync repository tracks (`git ls-files` is not empty, also
   when it lists the `skills` entry itself) →
   `conflict`, reason `tracked`; the message says that the copy is in the sync repository and that
   its deletion syncs to other Macs. A sync repository that Prowl cannot read →
   `conflict`, reason `sync_unavailable`. For `install` and `list`, a bundled skill that does not
   pass the **Prowl app rule** below (for example a `PROWL_SKILLS_DIR` root) → `conflict`, reason
   `source_not_app`, because a pull rejects such a link; use the CLI of the Prowl app. A local
   skills folder accepts any source, and `uninstall` does not check the source.
4. The slot: absent → install; a link whose destination, as written, is exactly the absolute path
   of this app's skill → already installed; a link that resolves to this app's skill but is written
   another way (for example relative) → `installed_different_source`, and `install` writes the
   absolute link again, because a sync keeps only that form; a dangling link → replace;
   a link to the same skill in another copy of the app that passes the Prowl app rule (for example
   Debug and Release) → replace, and `uninstall` removes it; any other link (also a plain
   `Foo.app/Contents/Resources/skills/<skill id>` folder without a Prowl `Info.plist`) or a real
   file or folder → `conflict`, reason `occupied`.
   For `uninstall`, a `tracked` or `occupied` slot is not a conflict of the profile: the item stays
   as it is, its result has the `reason`, and the other slots are handled.
5. In a synced folder, `install` writes the missing exclude lines of the profile, asks Git about
   every slot in one `git check-ignore --stdin -z --verbose --non-matching` call, and removes the
   lines that it wrote. Each record is read; the exit code is not used. A slot that Git does not
   ignore (a `!` negation in a `.gitignore` wins over `.git/info/exclude`) → `conflict`, reason
   `not_ignored`; the message names the rule. This runs for all profiles before any link is
   written, so `--profile` with several profiles stays all or nothing, and lines that existed
   before stay.

The **Prowl app rule** (`ProwlSkills.isProwlAppSkill`) decides the install source, a link to
another app copy, and a link that a sync keeps. All of these must hold:

- the path is absolute;
- its real path (every link resolved) exists and is outside the data root (`~/.prowl`, which holds
  `config/`), so no content of the sync repository can pass;
- the real path is `<name>.app/Contents/Resources/skills/<skill id>`, and that `.app` has a
  `Contents/Info.plist` whose `CFBundleIdentifier` is `com.onevcat.prowl` or starts with
  `com.onevcat.prowl.` (Debug `com.onevcat.prowl.debug`, acceptance copies
  `com.onevcat.prowl.acceptance.*`).

For `install`, all slots of one profile are all or nothing. For a synced folder, `install` makes sure that
`<root>/config/.git/info/exclude` holds the exact line `/profiles/<UUID>/skills/<skill id>`
before it creates the link (the line is added only when absent; the write is atomic), so Git never
sees the link. `uninstall` removes the link and exactly that line; other lines stay, also the
line of an item that it keeps (without the line, the next sync could push that item). `list` never
writes. A pull and `prowl sync status` of config sync keep such a link, and the sync warnings do not
report it as linked content, only when all of these hold: it is a direct child
`profiles/<UUID>/skills/<skill id>`, its destination (as written, not resolved) is absolute and
passes the Prowl app rule, `.git/info/exclude` has its exact line, and Git really ignores it (one
`git check-ignore` call for all such links; a tracked link or a negation fails, and an unknown
answer fails). A dangling link (the app moved) is also kept when its absolute, standardized
destination has no `..`, has the `<name>.app/Contents/Resources/skills/<skill id>` shape outside the
data root, and the deepest existing entry of that path resolves outside the data root; it cannot
load content, and `install` shows it as `broken` and replaces it. Any other link makes the folder unsafe, as before: the pull removes the managed
home link and reports `PROFILE_FILE_CONFLICT`. Before each commit, a sync checks every link with an
exact exclude line in the same way; if Git would store one, the commit stops with
`SKILL_LINK_NOT_IGNORED` and nothing is committed or pushed. Moving a local skills folder that holds a link into sync still
fails; the message says to run `prowl skills uninstall --profile <UUID>` first, move, then install
again.

Codex with `CODEX_HOME` still reads `$HOME/.agents/skills` (verified with Codex 0.179.0
`codex debug prompt-input`). A skill that is linked into a Codex profile home and into
`~/.agents/skills` is therefore listed twice for that profile, as with the `codex` and `agents`
targets in the user home.

### Conflict policy

- Without `--profile`: a conflict in the user home fails the whole command with
  `INSTALL_CONFLICT` before any change, also before any change in a profile home. A profile that
  is `skipped` or in `conflict` does not fail the command: it is reported with its `reason` and a
  `message` that says what to do, and the exit code is 0.
- With `--profile`: a conflict in a named profile fails the command with `INSTALL_CONFLICT`, all
  or nothing over all named profiles. For `install`, a named profile with no home is
  `PATH_NOT_FOUND`.
- In a profile home, `uninstall` removes only links to this app, links to another copy of the app,
  and dangling links. A real file or folder, a foreign link, and a tracked copy stay and are
  reported as unchanged; they do not stop the removal of the other links, and the exit code is 0.
  Only an unsafe home (`home_unsafe`, `skills_unsafe`) or an unreadable sync repository
  (`sync_unavailable`) is a `conflict`, with the same split as above.

### Selection and defaults

- Skills: with no ids, `install` and `uninstall` act on every `user`-audience bundled skill.
  Explicit ids must be bundled (`SKILL_NOT_FOUND`). Naming a `workflow`-audience skill in
  `install` fails with `SKILL_NOT_INSTALLABLE` before any change; `uninstall` and `path` accept
  any bundled id.
- Targets: with no `--target`, `install` acts on every detected target and fails with
  `TARGET_NOT_FOUND` when none is detected and no profile is eligible; `uninstall` acts on every detected target and
  succeeds with an empty `results` array when none is detected.
- Results are ordered skills (bundle order) × targets (table order). Repeated ids are
  collapsed; input order does not affect output order.

### Link semantics

- One absolute directory symlink per skill × target: `<skills dir>/<skill id>` → the bundled
  skill directory. The target's skills directory is created when missing.
- An existing symlink is replaced whether it is live or dangling, so `install` doubles as the
  repair for `broken`. A real file or directory is never replaced or removed: every selected
  slot is checked first and one conflicting slot fails the whole command with
  `INSTALL_CONFLICT` and no change.
- `uninstall` removes only symlinks, dangling ones included, regardless of where they point.
  A `not_installed` slot is reported unchanged.
- Each slot is re-read immediately before it is acted on. Targets whose skills directories
  alias the same folder (for example `~/.claude/skills` and `~/.codex/skills` both symlinked to
  one synced directory) therefore share one link: the first pair installs or removes it and the
  later pair reports `before == after` (`installed` / `not_installed`) instead of failing or
  relinking. `before` in each result is that per-slot reading, not the pre-command listing.
- An unexpected filesystem failure after the conflict check fails with `SKILLS_FAILED`; slots
  processed before the failure keep their new state, so re-run the command after fixing the
  cause.

### Status values

| `status` | Meaning |
| --- | --- |
| `not_installed` | Nothing occupies the slot. |
| `installed` | A symlink that resolves to this app's bundled skill directory. |
| `installed_different_source` | A symlink to another live location (for example a Debug build) — `destination` names it — or a real file/directory (`destination` absent). |
| `broken` | A dangling symlink; `destination` names where the app used to be. `install` repairs it. |

`destination` is the link target resolved against the link's directory. The schema ties it to
the status: it is required for `broken`, optional for `installed_different_source` (present
for a foreign symlink, absent for a real file or directory, so its absence identifies a
non-symlink occupant), and forbidden for `installed` and `not_installed`.

A profile entry of `list` uses the same four values, and two more. In a profile entry,
`installed_different_source` is a link that `install` replaces with the exact absolute link: a
link to another copy of the app, or a link to this app's skill that is written in another way
(for example a relative path). For the second kind, `destination` is the link text as written,
not the resolved target. Any other link or item is a `conflict`.

| `status` | Meaning |
| --- | --- |
| `skipped` | The home does not exist yet (`reason: home_missing`). |
| `conflict` | `install` refuses this slot. `reason` is `home_unsafe`, `skills_unsafe`, `sync_unavailable`, `tracked`, `source_not_app`, `not_ignored`, or `occupied`. |

`reason` is required for `skipped` and `conflict` and forbidden otherwise. `destination` is
required for `installed_different_source` and `broken`, optional for `conflict` (a foreign link),
and forbidden otherwise.

## Success: `list`

```json
{
  "ok": true,
  "command": "skills",
  "schema_version": "prowl.cli.skills.v1",
  "data": {
    "action": "list",
    "skills": [
      {
        "id": "prowl-cli",
        "name": "prowl-cli",
        "description": "Use the Prowl CLI (`prowl`) to inspect or control a running Prowl GUI app…",
        "audience": "user",
        "path": "/Applications/Prowl.app/Contents/Resources/skills/prowl-cli",
        "targets": [
          { "id": "claude", "detected": true, "path": "/Users/me/.claude/skills/prowl-cli", "status": "installed" },
          { "id": "codex", "detected": true, "path": "/Users/me/.codex/skills/prowl-cli", "status": "broken", "destination": "/Volumes/Old/Prowl.app/Contents/Resources/skills/prowl-cli" },
          { "id": "agents", "detected": false, "path": "/Users/me/.agents/skills/prowl-cli", "status": "not_installed" }
        ],
        "profiles": [
          {
            "id": "6F0C2A2E-1B7A-4C9D-9E59-2D2C1E7C0B11",
            "name": "Work",
            "runtime": "claude",
            "path": "/Users/me/.prowl/agent-profiles/6F0C2A2E-1B7A-4C9D-9E59-2D2C1E7C0B11/skills/prowl-cli",
            "status": "installed",
            "synced": true
          }
        ]
      }
    ]
  }
}
```

`path` is the canonical bundled directory; each target `path` is the link slot for that
skill. `workflow`-audience skills are listed with their status so a manual link is visible,
but they are never selected for installation. `profiles` has one entry for each eligible profile
(`id`, `name`, `runtime`, `path` of the slot, `status`, `synced`, and optional `reason` and
`destination`).

## Success: `install` and `uninstall`

```json
{
  "ok": true,
  "command": "skills",
  "schema_version": "prowl.cli.skills.v1",
  "data": {
    "action": "install",
    "scope": "project",
    "root": "/Projects/App",
    "results": [
      {
        "skill": "prowl-cli",
        "target": "claude",
        "path": "/Projects/App/.claude/skills/prowl-cli",
        "before": "broken",
        "after": "installed"
      }
    ],
    "note": "Project-scope skill links are absolute paths specific to this Mac. Prowl never edits Git state; exclude them yourself (for example in .git/info/exclude) if they should stay out of version control."
  }
}
```

`root` is the scope root (`$HOME` for `user`, the project root for `project`). `before` and
`after` are the slot status before and after the change; an `uninstall` result ends in
`not_installed`, except for an item that it keeps in a profile home. `note` is present only for project scope, exactly once per response.

For user scope, `profiles` has one entry for each profile in scope (empty when none):

```json
{
  "id": "6F0C2A2E-1B7A-4C9D-9E59-2D2C1E7C0B11",
  "name": "Work",
  "runtime": "claude",
  "path": "/Users/me/.prowl/agent-profiles/6F0C2A2E-1B7A-4C9D-9E59-2D2C1E7C0B11/skills",
  "synced": false,
  "status": "ok",
  "results": [
    { "skill": "prowl-cli", "target": "claude", "path": "/Users/me/.prowl/agent-profiles/6F0C2A2E-1B7A-4C9D-9E59-2D2C1E7C0B11/skills/prowl-cli", "before": "not_installed", "after": "installed" }
  ]
}
```

`status` is `ok` (every slot was handled; `results` has them), `skipped` (`install` only), or
`conflict`. When `uninstall` keeps an item, its result has `before` and `after`
`installed_different_source`, the `reason` `occupied` or `tracked`, and, for a foreign link, its
`destination`. For
`skipped` and `conflict`, `reason` and `message` are required and `results` is empty. `path` is
`<home>/skills`. A link to another copy of the app is `before: installed_different_source`.
Project scope has no `profiles` field.

## Success: `path`

```json
{
  "ok": true,
  "command": "skills",
  "schema_version": "prowl.cli.skills.v1",
  "data": {
    "action": "path",
    "skill": {
      "id": "reviewer",
      "name": "Reviewer",
      "audience": "workflow",
      "path": "/Applications/Prowl.app/Contents/Resources/skills/reviewer"
    }
  }
}
```

## Text output

- `list` prints one block per skill (id, name, audience tag) with one line per target:
  status (`installed`, `not installed`, `linked elsewhere`, `real file or directory`,
  `broken link`), link slot, `→ <destination>` for a foreign or dangling link, and
  `(target not detected)` when applicable.
- `install` / `uninstall` print one line per result: `installed`, `repaired`, `replaced`,
  `unchanged`, `removed`, or `not installed`, followed by `skill → target` and the slot path.
  An item that `uninstall` keeps in a profile home is `unchanged (real file or dir)`,
  `unchanged (linked elsewhere)`, or `unchanged (tracked in sync)`.
  A profile result shows `skill → profile <name> (<runtime>)`. Each profile that is `skipped` or in
  `conflict` gets one `! profile <name> (<runtime>) skipped|conflict: <message>` line, and a last
  line `! N profile(s) skipped.` counts them.
- `list` prints one `profile` line per eligible profile under each skill, with its status, slot,
  and `(name, runtime[, synced])`.
- `path` prints exactly the bundled directory followed by a newline, for `$(…)` use.
- The project-scope note is written once to stderr, prefixed `note:`, in text mode only. JSON
  mode keeps it in `data.note` and writes nothing to stderr, so stdout stays one envelope.
- Errors follow the common text form `error [CODE]: message` on stderr with empty stdout.

## Errors

`SKILL_NOT_FOUND`, `SKILL_NOT_INSTALLABLE`, `TARGET_NOT_FOUND`, `TARGET_NOT_UNIQUE`, `INSTALL_CONFLICT`,
`BUNDLE_NOT_FOUND`, `INVALID_SKILL_FRONTMATTER`, `INVALID_ARGUMENT`, `PATH_NOT_FOUND`,
`PATH_NOT_DIRECTORY`, and `SKILLS_FAILED` use the common error envelope with
`schema_version: "prowl.cli.skills.v1"`. Because the command never uses the socket,
`APP_NOT_RUNNING`, `SOCKET_PERMISSION_DENIED`, and `TRANSPORT_FAILED` cannot occur. See
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).
