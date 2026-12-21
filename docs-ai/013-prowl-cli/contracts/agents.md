# `prowl agents` Contract

Current version: `prowl.cli.agents.v1`.

```bash
prowl agents [--gone] [--json]
```

The command is global discovery and accepts no target selector. It returns
`count` and an `agents` array. Each entry has its canonical pane `id`, detected
agent `type`/`name`, `status`, `raw_state`, optional `detection_reason` and `screen_reason`,
`last_changed_at`, project/worktree/tab/pane metadata, and optional session
attribution. Each detected row also contains `signals`, whose `channels` describe current
process/session-epoch evidence by normalized source, confidence, observed event kinds, and
last-seen time. Optional `last` and `last_binding` preserve the latest eligible diagnostic;
stale or unbound evidence never becomes current coverage. Evidence-only shell panes do not
create roster rows. Text output additionally shows a current-process `pN` handle.

Each row also has `agent_id` (docs-ai 103 A6a): the durable record of an agent that Prowl
started from a Profile, or `null` when the pane has no record. The field is additive; an
older app omits it. Text output appends `agent=<id>` when there is a record.

## Gone records

`prowl agents --gone` lists the records that are gone, newest `changed` first, with the same
command and schema version. The data is `count` and a `gone` array (not `agents`), so a
consumer cannot take a gone record for a live row. Each entry has `agent_id`, `profile`
(`id`, `name` or `null` when the Profile no longer exists), `runtime`, `session_id` (`null`
when Prowl never knew the session with `exact` confidence), `worktree` (`id`, `path`,
`branch`), `last_pane` (pane UUID), `gone_reason` (`pane-closed`, `agent-exit`, `restart`),
and `changed` (ISO-8601). A record exists only for a Profile launch, and only in the instance
that owns the data folder; a second instance answers `--gone` with `AGENTS_FAILED`. The
request sends `gone` only when it is set. An app from before `--gone` ignores the flag and
returns the live roster; the CLI then fails with `AGENTS_FAILED` and asks to update Prowl.

`detection_reason` can report `native.working`, `native.blocked`, or `native.idle`
for process-scoped native evidence, and `osc.working`, `osc.idle`, `osc.done`,
`osc.error`, `osc.blocked.<permission|question|auth|unspecified>`, or
`osc.childBlocked.<kind>` when a verified OSC 7501 producer's root record decides
(docs-ai 079; Claude Code 2.1.295 and later since slice 3, Pi 1.1.0 and later since slice 4,
Oh My Pi 18.8.7 and later since 079.006, Codex 0.163.0 and later since 079.007). `raw_state` and `screen_reason` still describe the screen; while an
`osc.*` decision holds, the screen is not read, `screen_reason` is `screen.delegated`,
and `raw_state` is the last scan before delegation. Provider selection does not change
public session attribution or signal confidence; see
[agent detection](../../../docs/components/agent-detection.md). Only `status` says
whether the agent needs a person; a reason never does on its own.

Use `prowl agents read <pN|pane-uuid>` for a semantic agent snapshot. A process inside
a Prowl pane can report cooperative runtime events with `prowl agents signal`; these
commands have separate [read](agents-read.md) and [signal](agents-signal.md) contracts.
Condition and exact-receipt waiting, and re-dispatching a new task into an existing agent
pane with `prowl agents dispatch`, are specified by [agents-wait](agents-wait.md).
The complete roster response schema is
`#/$defs/agentsResponse` (data `#/$defs/agentsData`, or `#/$defs/agentsGoneData` for
`--gone`) in
[`schema-bundle.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).
