# 102.002 — S1: Connect

## Context

The plan had three slices. Its S1 held setup, pull, push, conflicts and dry run, which is too
large for one review. S1 is now only the connection; the slice table in
[000-plan.md](000-plan.md) has four slices.

## Change

- `Shared/Sources/ProwlCLIShared/ConfigSync/` holds the shared code:
  - `ConfigSync` is the entry point (status, setup, disconnect) with the lock;
  - `GitConfigSyncBackend` does discovery, the boundary checks and status;
  - `GitConfigSyncSetup.swift` holds the setup rows, the choice rule and Replace;
  - `ConfigSyncShell` runs `git` and `gh` without prompts, through `WorkflowScriptExecutor`;
  - `ConfigSyncGitRemote` has the URL and `ls-remote` text rules;
  - `ConfigSyncState` holds `sync.json`, `ConfigSyncPaths` and `ConfigSyncLock`.
- `Shared/Sources/ProwlCLIShared/SyncCommandPayload.swift` holds the `prowl.cli.sync.v1` data.
- `CLI/Sources/prowl/Commands/SyncCommand.swift` and `CLI/Sources/prowl/Output/OutputRenderer+Sync.swift`
  add `prowl sync setup git`, `status` and `disconnect`.
- `UserGlobalSettingsStore.watchedPaths()` includes the folder that holds `config/`, so the app
  sees a `config/` that a rename puts in place.
- Contract: `docs-ai/013-prowl-cli/contracts/sync.md` and the schema bundle. User docs:
  `docs/components/cli.md`.

**Deviation from the plan.** Setup puts `.DS_Store` in `.git/info/exclude`, not in a committed
`.gitignore`. The exclude file stays on the Mac, so every setup row (also a clone) reaches the
same state without a commit of its own.

## Refs

PR (S1 of 102).
