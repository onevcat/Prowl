# 101.003 — S2: Workflows Folder

## Context

S2 of the [plan](000-plan.md): the user's workflows were the last portable data outside
`~/.prowl/config/`.

## Change

- `WorkflowSources` (`Shared/Sources/ProwlCLIShared/WorkflowDiscovery.swift`) has the new
  path `config/workflows`, the old path, and `migrateUserDirectory`. `userDirectory` gives
  the old path while it exists and the new one does not, so a move that failed is not fatal.
- `ProwlPaths.migrateUserWorkflows` runs the move at the start of `ProwlApp.init`. It does
  nothing inside the unit-test host.
- The app reads the folder through `ProwlPaths.userWorkflowsDirectory`, so a Debug instance
  with `PROWL_DEBUG_DATA_DIRECTORY` no longer reads the real `~/.prowl/workflows`.
- The CLI takes both paths as user scope when it infers the scope of a file.

| State before launch | Result |
| --- | --- |
| `~/.prowl/workflows` is a folder | Moved to `config/workflows`; the old path is a relative link to it |
| `~/.prowl/workflows` is a link | Not moved; `config/workflows` is a link to the same place |
| `config/workflows` exists | Nothing |
| Neither exists | Nothing; the new path is used |

## Refs

PR: (fill in)
