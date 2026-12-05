# 099.009 — C1b: the Mirror Host accepts project setup

## Context

Slice C1 of [000-plan.md](000-plan.md) is delivered in two halves (see
[007](007-c1a-host-profile-setup.md)). C1a has the Profile half and the parts that both halves
use: device-bound receipts, the toast and the log line on the Mac. C1b is the project half:
the Host lets a paired device run the commands of B2 ([006](006-b2-projects-cli.md)).

## Change

- **Wire** (`Mirror/Shared/MirrorCommand.swift`): four `MirrorCommandRequest.Command` cases with
  the case names of the CLI: `projectsSuggest(Empty)`, `foldersList(FolderList)`,
  `projectsResolve(ProjectPath)` and `projectsAdd(ProjectAdd)`. Each body names every key it
  accepts (`MirrorSetupKeys`); another key is an invalid payload. `projectsSuggest` takes a
  `SetupEmpty` body for that reason; the older commands keep `Empty`, which ignores keys. `ProjectAdd.expectedRoot` is
  required: a remote add always carries the root that the person confirmed, as the plan says
  (the CLI keeps it optional).
- **Host** (`MirrorCommandService`):
  - The three reads keep no receipt; `projectsAdd` keeps one, bound to the device (C1a).
  - `validate` refuses a path that is not absolute, that holds a NUL, or that is longer than
    the input limit, for `path` and `expected_root`, before the command runs.
  - A project add reports its change when its save ends, not when the command answers: the
    command can time out first, and the list of the Mac changes all the same. The service
    runs each command with a `RemoteChangeReceiver` for the device that sent it.
    `projects add` hands that receiver to `BackgroundRepositoryAddEvents` under the request
    ID of the add, and the add calls it once when it has saved. A save that stored the
    project shows the toast; an add of a project that the Mac had, an add that stored
    nothing, a repeat with the same request ID (it returns the retained answer and starts no
    add) and the local CLI (no receiver) show none. An add that stored the project but whose
    load failed or was late answers `PROJECTS_FAILED` with `details.added` (a change to
    `projects add` of B2), so the device knows that the list changed.
  - Capability `project-add-v1` (`MirrorHost`).
- **iOS**: the demo Host answers the four commands `UNSUPPORTED`, and the UI fixture throws, as
  for the Profile commands, so the client compiles before D2.
- **Docs**: `docs/remote-mirror.md` (section "Add projects from a paired device"),
  `docs/remote-mirror-wire.md`.

## Decisions in this slice

- **The folder policy stays in the command (B2), not in the Host.** The local CLI and a remote
  request pass the same code, as for the Unrestricted rule of B1. The Host adds only what
  must hold before a request is retained: a full, bounded path.
- **The toast names the project, not the path.** The path can be long and holds the user's
  folder layout; the log line has neither, only the kind of change and the device ID (C1a).

## Verification

- `MirrorProjectSetupTests`: an add that stored the project but did not load shows the toast
  once, also for a repeat; a save that ends after the command answered and after a repeat
  shows it once, when it ends; an add that stored nothing shows none; an add stores once, a repeat returns the retained result and
  shows no second toast; a project that the Mac had shows no toast; a retained add answers
  only the device that sent it; the reads keep no receipt and a protected folder answers
  `FOLDER_NEEDS_MAC`; a path that is not absolute is refused; the wire form decodes as the CLI
  input; a remote add without `expected_root`, or with another key, does not decode.

## Refs

PR: #1204 (stacked on #1200, with #1199 merged in).
