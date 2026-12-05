# 079.009 — Copilot, Qwen Code, and Qoder verified

## Context

A second survey of the nine agents left unverified by [008](008-more-producers.md) found
three current releases that report OSC 7501 with their own `app`. This amendment repeats
the producer flip for them. The survey and every observation are in
[producer-baseline.md](producer-baseline.md).

## Change

| Layer | Files | What |
| --- | --- | --- |
| Support table | `App/Sources/Domain/AgentDetection/ProgramStatusEvidence.swift` | `level(for:)` returns `.verified` for `.copilot`, `.qwen`, `.qoder`; `programStatusApp` maps them to `copilot`, `qwen-code`, `qodercli` |
| Copilot launch | `ProgramStatusEvidence.swift`, `App/Sources/Domain/AgentDetection/ProgramStatusRecordStore.swift` | the first Copilot `idle` root of a process is ignored; the store keeps the root it replaced (`previousRoot`); only an earlier root that is also eligible (Copilot's `app`, after the process started) makes a later `idle` count |
| Tests | `App/Tests/AgentCoordinatorProgramStatusTests.swift`, `App/Tests/WorktreeTerminalStateProgramStatusTests.swift`, `App/Tests/ProgramStatusRecordStoreTests.swift` | table, attribution fence, terminal publication, the Copilot launch rule, and the store field |
| Docs | `docs/components/agent-detection.md`, `docs/components/terminal.md`, `docs-ai/068-agent-state-providers/architecture.md`, [producer-baseline.md](producer-baseline.md) | producer list and replay tables |

The push path, delegated schedule, settle window, release paths, readiness, and CLI surface
are unchanged. Screen rules stay as the fallback for versions that do not report.

## Decisions

- **No version gate.** As for earlier producers, a report is the only signal. Copilot
  1.0.107 and Qwen Code 0.26.9 are the first releases with support (Copilot release notes,
  [QwenLM/qwen-code#16407](https://github.com/QwenLM/qwen-code/pull/16407)). Qoder 1.1.93
  already had it; the first version is not known.
- **Copilot's first `idle` is the screen's.** Copilot reports `idle` as soon as it mounts,
  also while the folder trust dialog waits for an answer. Under that report the pane read
  Idle, so `agents wait --until idle` resolved and a dispatch was admitted into the dialog.
  The rule is narrower than Amp's: only the first root of the process is ignored, because
  Copilot also sends `idle` when a turn is interrupted, and that one must decide. A root
  that a predecessor left behind (killed without `clear`) or another program's root in the
  same pane does not count as earlier.
- **Qwen Code and Qoder need no rule.** Qoder reports its trust dialog as
  `blocked:kind=permission` and sends `idle` only when the composer is ready. Qwen Code
  showed no trust dialog in the replay and sent `idle` when the composer was ready.

## Boundaries

| Boundary | Handling |
| --- | --- |
| Copilot cancels with Ctrl+C; Esc does nothing during a turn | `osc.idle` after Ctrl+C; follows the producer |
| Copilot `blocked` during the trust dialog | none: the screen rule reads Blocked until the first report after the mount `idle` |
| Copilot sends no support query | reports are accepted without one |
| Qoder sends its support query and then DA1 as a fence | Ghostty answers in order. `scripts/program_status_probe.py` answers DA1 first, so Qoder decides the terminal does not support the protocol and sends nothing in the harness; run it with `QODER_PROGRAM_STATUS=1` there |
| Qoder takes an Enter in the same write as pasted text | the replay sends the prompt and Enter as two writes, as for Oh My Pi |
| Qwen Code without credentials | `blocked:kind=auth` at mount; `osc.blocked.auth` |
| `agents dispatch` to Qoder | admitted, but the multi-line prompt stays in Qoder's box as a paste: Qoder has no composer adapter, and it takes the Enter that follows the text as part of the paste. Not caused by this change (delivery does not read program status); left for a separate fix |
| `msg` | not logged or published; Qwen Code puts provider text there |

## Verification

Replayed in an isolated Debug instance (see [producer-baseline.md](producer-baseline.md)).
Qwen Code ran against a local OpenAI-compatible mock, because mbp14 has no Qwen login; the
mock answers `ok`, returns a `run_shell_command` or `ask_user_question` tool call, streams
slowly, or fails with 401 when the prompt asks for it. Copilot and Qoder used their signed-in
accounts.

Not run: `make measure-cpu`.

## Refs

Survey and replay tables: [producer-baseline.md](producer-baseline.md). Previous flip:
[008-more-producers.md](008-more-producers.md).
