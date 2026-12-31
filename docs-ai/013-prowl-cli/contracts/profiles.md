# `prowl profiles` Contract

## Status

Current versions: `prowl.cli.profiles.v1` (`profiles list`),
`prowl.cli.profiles.runtimes.v1`, `prowl.cli.profiles.add.v1`,
`prowl.cli.profiles.update.v1`.

`profiles list` is the read-only discovery surface for CLI-driven Profile launches.
`profiles runtimes`, `profiles add` and `profiles update` (added 2026-12-05, docs-ai 099) let
a caller make a Profile and change its basic fields. Remote Mirror reaches them through the
same router.

## Input

```bash
prowl profiles list [--json]
```

The command accepts no target. It returns every persisted Agent Profile, including disabled
profiles, in Settings list order. It does not trigger or wait for an availability refresh.

## Success

```json
{
  "ok": true,
  "command": "profiles",
  "schema_version": "prowl.cli.profiles.v1",
  "data": {
    "count": 2,
    "profiles": [
      {
        "id": "…",
        "name": "Reviewer",
        "enabled": true,
        "runtime": "claude",
        "availability": {
          "status": "available"
        },
        "model": "claude-opus-5-5",
        "reasoning_effort": "high",
        "icon": "checkmark.seal",
        "description": "Reviews a change before it is merged.\nUse it when the author used a different model."
      },
      {
        "id": "…",
        "name": "Offline",
        "enabled": false,
        "runtime": "codex",
        "availability": {
          "status": "unavailable",
          "reason": "Codex is not on your shell's PATH"
        }
      }
    ]
  }
}
```

- `id` is the canonical selector for `create tab|pane --profile`.
- `enabled` is launch admission. Disabled profiles remain discoverable but cannot launch.
- `runtime` is the stable `AgentProfileRuntime` machine token.
- `availability.status` is `available`, `unavailable`, or `unknown`. It reflects only the
  current login-shell executable probe: positive and negative answers are authoritative;
  `unknown` means the asynchronous probe has not completed. Runtime-home heuristics used by
  the UI and one-time Profile seeding are deliberately not part of this contract.
- `model`, `reasoning_effort` and `icon` (an SF Symbol name) appear only when the Profile sets
  them (added 2026-11-06 for the iOS mirror's New Session sheet, docs-ai 089 S3). They describe
  the Profile; launches still read the full Profile on the Mac.
- `description` (added 2026-12-30, docs-ai 103.045) appears only when the Profile has one. It is the text of the person
  about what the Profile is for and when to use it: plain text, also with line breaks, at most 2,000 characters.
  `profiles add` and `profiles update` cannot set it. A duplicate keeps it.
- `availability.reason` is optional human-readable context. Automation must branch on
  `status`, not parse this message.
- `revision`, `execution_mode`, `effective_execution_mode` and `has_advanced` (added
  2026-12-05, docs-ai 099) are always present from that version:
  - `revision` is an opaque token of the whole stored Profile. It changes when any field
    changes, also a field that this command does not return, and every token is new after a
    restart of Prowl. Send it back as `base_revision` or `source_revision`; do not parse it.
  - `execution_mode` is the mode the Profile selects: `standard` or `unrestricted`.
  - `effective_execution_mode` is the mode that takes effect: `standard`, `unrestricted`,
    or `follows_extra_arguments` (the Profile has Extra Arguments, and Prowl reads no
    unrestricted mode from them).
  - `has_advanced` is true when the Profile has environment rows, Extra Arguments or a
    Dedicated Home. No command returns their values.
- `trust_project_folders` (added 2026-12-21, docs-ai 103/007, experimental until release 1 of
  103 is accepted) is true when the Profile trusts project folders and its runtime can: a
  launch in a Git repository or worktree of Prowl gets the trust arguments of the runtime, and
  the runtime does not ask to trust the folder. Other folders still ask. Absent in older
  versions.

Availability is advisory and never controls launch admission.

## `profiles runtimes`

```bash
prowl profiles runtimes [--json]
```

The command accepts no target. It starts the login-shell availability probe and waits for
it, then returns every runtime that Prowl knows, in a fixed order:

```json
{
  "ok": true,
  "command": "profiles.runtimes",
  "schema_version": "prowl.cli.profiles.runtimes.v1",
  "data": {
    "count": 18,
    "runtimes": [
      {
        "runtime": "codex",
        "name": "Codex",
        "availability": { "status": "available" },
        "supports_model": true,
        "supports_reasoning_effort": true,
        "execution_modes": ["standard", "unrestricted"],
        "supports_project_trust": false,
        "models": [
          { "id": "gpt-5.6-sol", "reasoning_efforts": ["low", "medium", "high"] },
          { "id": "my-gateway-model" }
        ],
        "reasoning_efforts": ["low", "medium", "high", "xhigh", "max", "ultra"]
      }
    ]
  }
}
```

- `supports_model`, `supports_reasoning_effort` and `execution_modes` say which fields a
  Profile of the runtime can set. A write that sets another field fails with
  `INVALID_ARGUMENT`. An empty `execution_modes` means the runtime has no mode choice.
- `supports_project_trust` (added 2026-12-21, docs-ai 103/007) is true when a Profile of the
  runtime can set `trust_project_folders`. Today only Pi can (`--approve`, Pi 0.79.0 or later).
- `models` and `reasoning_efforts` are suggestions, not a closed list: the catalog of the
  installed agent when it has one, else the built-in list, then the values that stored
  Profiles of the runtime use. A model's own `reasoning_efforts`, when present, replaces the
  runtime list for that model; an empty list means the model takes no effort.

## `profiles add`

```bash
prowl profiles add --runtime <runtime> --name <name> [--model <id>] [--reasoning-effort <effort>]
    [--execution-mode <standard|unrestricted>] [--trust-project-folders <true|false>] [--id <uuid>]
    [--confirm-unrestricted] [--json]
prowl profiles add --duplicate-of <profile-uuid> --source-revision <revision> [--name <name>] [--model <id>]
    [--reasoning-effort <effort>] [--execution-mode <standard|unrestricted>]
    [--trust-project-folders <true|false>] [--id <uuid>] [--confirm-unrestricted] [--json]
```

Wire input (`profilesAdd`): `id` (required UUID; the CLI makes one without `--id`), `name`,
`runtime`, `model`, `reasoning_effort`, `execution_mode`, `trust_project_folders`, `duplicate_of`,
`source_revision`, `confirm_unrestricted` (default `false`).

- The new Profile is stored at the end of the list, enabled. The command does not change the
  selection, the focus or the front window.
- **Repeat.** When a Profile with `id` exists, the command returns it with `created: false`
  and tests nothing else. A caller that lost the response repeats the request with the same
  `id`.
- **From fields.** `runtime` and `name` are required.
- **Duplicate.** `duplicate_of` and `source_revision` are required; `runtime` is absent or the
  runtime of the source. The copy keeps every setting of the source that the input does not
  carry, also Extra Arguments and environment rows, which never leave the Mac. It does not
  keep the Dedicated Home. Without `name` the copy is named `<source name> Copy`. A
  `source_revision` that is not the present revision of the source fails with
  `PROFILE_CONFLICT`.

Success data: `profile` (the item shape of `profiles list`) and `created`.

## `profiles update`

```bash
prowl profiles update <profile-uuid> --base-revision <revision> [--name <name>] [--model <id>]
    [--reasoning-effort <effort>] [--execution-mode <standard|unrestricted>]
    [--trust-project-folders <true|false>] [--confirm-unrestricted] [--json]
```

Wire input (`profilesUpdate`): `id`, `base_revision` (both required), `name`, `model`,
`reasoning_effort`, `execution_mode`, `trust_project_folders`, `confirm_unrestricted` (default
`false`).

- Only the fields that are present change. At least one is required. An empty `model` or
  `reasoning_effort` clears the field, which means the default of the runtime.
- `runtime` cannot change: a runtime change resets most fields, so the caller adds a Profile.
- A `base_revision` that is not the present revision fails with `PROFILE_CONFLICT`, and
  nothing is stored. The caller reads the Profile again. The test and the write are one step.
- The command does not change the selection, the focus or the front window.

Success data: `profile`, with its new `revision`.

## Rules for both writes

- **Text fields.** `name`, `model` and `reasoning_effort` are at most 256 UTF-8 bytes and
  carry no control characters; spaces at the ends are removed. `name` must not be blank.
- **Folder trust.** `trust_project_folders: true` fails with `INVALID_ARGUMENT` for a runtime
  whose `supports_project_trust` is false. `false` is accepted for every runtime.
- **Unrestricted.** The command computes the effective mode of the Profile that it would
  store. When it is `unrestricted` and `confirm_unrestricted` is not `true`, nothing is stored
  and the command fails with `UNRESTRICTED_NEEDS_CONFIRMATION`. `error.details` has
  `effective_execution_mode` (`unrestricted`) and `cause`: `execution_mode` (the selected
  mode) or `extra_arguments` (a duplicate or an update of a Profile whose Extra Arguments
  ask for the unrestricted mode). The rule applies to every write of such a Profile, also
  one that changes only its name. The caller repeats the request with the flag and the same
  revision, so the confirmation is for the version the person saw.

## Errors

All four commands use the common error envelope in
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).

| Code | Commands | Meaning |
| --- | --- | --- |
| `PROFILES_FAILED` | all | The Profiles or runtimes could not be read, or the settings file could not be written. A failed write stores nothing, so the same request can be repeated |
| `INVALID_ARGUMENT` | `add`, `update` | A missing, malformed or unsupported field |
| `PROFILE_NOT_FOUND` | `add`, `update` | No Profile has the ID of `duplicate_of` or of the update |
| `PROFILE_CONFLICT` | `add`, `update` | The Profile changed after the caller read it, or Prowl restarted |
| `UNRESTRICTED_NEEDS_CONFIRMATION` | `add`, `update` | See "Unrestricted" above; carries `details` |
