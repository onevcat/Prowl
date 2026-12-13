# 102.004 — S3: Findings

## Context

S2 could push any content. S3 adds the scan that the plan calls "Findings", so that S1 to S3
can ship as one release.

## Change

- `Shared/Sources/ProwlCLIShared/ConfigSync/ConfigSyncScanner.swift` holds the rules (GitHub,
  OpenAI, Anthropic, Slack and AWS tokens with a boundary and a minimum length; a private key
  header; a home path as a note) and a parser for `-U0` diffs and `git log -p` output.
- `GitConfigSyncFindings.swift` has three scans:
  - the local changes, through a temporary index (the real index is not touched);
  - a folder that is not a repository yet (setup);
  - the outgoing commits with `--remerge-diff`.
  It also gives the `FINDINGS_BLOCK_COMMIT` / `FINDINGS_BLOCK_PUSH` errors with
  `SyncFindingsDetails`.
- Setup scans in its checks, before any write and before `--create`. A transfer scans before
  its local commit and before its push. A dry run reports the findings in `data.findings`
  and does not stop.
- The CLI has `--allow-findings` on `setup git`, `pull`, `push` and bare `prowl sync`.
- Docs: `docs/components/cli.md`, `docs/components/sync-settings.md`, the contract, the schema, and
  the `prowl-cli` skill.

**Deviation from the plan.** The plan said that a commit finding has no "anyway" in Settings.
The CLI `--allow-findings` covers both stages, because the user who passes it has checked the
values. S4 keeps the Settings rule.

## Refs

PR (S3 of 102).
