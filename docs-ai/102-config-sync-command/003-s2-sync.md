# 102.003 — S2: Sync

## Context

S1 connected a Mac. S2 moves the changes: `prowl sync` (commit, pull, push), `pull`, `push`
and `abort`, each with `--dry-run`, and the conflict handoff.

## Change

- `Shared/Sources/ProwlCLIShared/ConfigSync/GitConfigSyncTransfer.swift` implements the
  branch-pair table, the gate, the continuation of a merge, and the conditional push.
  `ConfigSync.transfer(_:dryRun:)` and `ConfigSync.abort(dryRun:)` hold the lock and record
  `last_run` and `pending_conflict` in `sync.json`, also when the run fails.
- `ConfigSyncConflict.swift` holds `SyncConflictDetails` (the `MERGE_CONFLICT` details) and the
  prompt for a coding agent. The conflict kind comes from the index stages; a first merge of
  two Macs gives "both added" for `profiles/index.json`.
- The CLI gets `prowl sync` (the hidden default subcommand `run`), `pull`, `push` and `abort`.
  `ExitError` and `OutputRenderer.renderError` carry `error.details`; the text output of a
  conflict lists the files and prints the prompt.
- Schema: `syncTransferData`, `syncAbortData`, and a `MERGE_CONFLICT` error that must have
  `syncConflictDetails`.
- Docs: `docs/components/cli.md`, `docs/components/sync-settings.md` (`prowl sync` is the first
  way; the manual steps stay), the contract, and the `prowl-cli` skill.

**Deviations from the plan.**

- The push sends the commit ID that the run checked, not a branch name, so `--set-upstream`
  does not apply. The first push writes `branch.<name>.remote` and `branch.<name>.merge`
  instead, which is what `--set-upstream` writes.
- A dry run predicts a local commit with a temporary index and a fixed committer identity, so it
  does not need the user's Git identity. During a merge, a dry run reports only whether the merge
  can be completed.
- A dry run of `sync` predicts the push part from the predicted pull. When the pull would merge,
  it counts the merge commit as one more outgoing commit.

## Refs

PR (S2 of 102).
