# `prowl agents` Contract

Current version: `prowl.cli.agents.v1`.

```bash
prowl agents [--gone [--all]] [--json]
prowl agents resume <agent-id> [--timeout <1...300>] [--json]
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

The optional `suspended` array lists gone records whose last known local process
still matches by PID and start time and is stopped. Each item contains `agent_id`,
`profile`, `runtime`, `worktree`, `pid` and `tasks`. Only `agents` contributes to
`count`. A suspended agent has no target pane. If the store read fails, the live
roster remains available without the suspended list.

## Gone records

The list excludes records whose last verified local process still exists, including
suspended processes. When no process can be verified, a foreground job in the last pane
also excludes the record. A shell at its prompt and the command itself are exceptions.
For both listing and resuming, the command must be the sole foreground process and
match the socket peer by PID and start time.

`prowl agents --gone` lists the records that are gone, newest `changed` first, with the same
command and schema version. The data is `count` and a `gone` array (not `agents`), so a
consumer cannot take a gone record for a live row. Each entry has `agent_id`, `profile`
(`id`, `name` or `null` when the Profile no longer exists), `runtime`, `session_id` (`null`
when Prowl never knew the session with `exact` confidence), `worktree` (`id`, `path`,
`branch`), `last_pane` (pane UUID), `gone_reason` (`pane-closed`, `agent-exit`, `restart`),
and `changed` (ISO-8601). Only a Profile launch in an instance with an open coordination store
creates a record. If another instance owns the store or opening it fails, `--gone` returns
`AGENTS_FAILED`. The request sends `gone` only when it is set. An app from before `--gone`
ignores the flag and returns the live roster; the CLI then fails with `AGENTS_FAILED` and asks
to update Prowl.

Text output is for a person and is not a contract: it groups the records by `gone_reason`, with local
times, and prints the resume command with a short ID or the reason why there is none. Without `--all`,
records with a closed pane or older than 7 days are only counted, unless they have open tasks. `--all` is
local to the CLI: the request does not have it, and the JSON always has all records.

Gone and suspended records include `tasks` with two nonnegative integers, including
zeros. Older apps omit both the counts and the suspended list.

- `given` counts undecided tasks this agent gave in state `pending`, `gone` or
  `interrupted`, plus undecided `completed` tasks with `--notify`.
- `held` counts interrupted tasks assigned to this agent. Neither count includes
  workflow steps or tasks without a recorded giver agent ID.

## Resume

```bash
prowl agents resume <agent-id> [--timeout <1...300>] [--json]
```

`<agent-id>` is the `agent_id` of a record, or its first characters (at least 4, case-insensitive) when
they are unique among the live and gone records. An exact ID wins. The response has the full ID.

Command `agents.resume`, version `prowl.cli.agents.resume.v1` (docs-ai 103 A6a). The command
starts the agent of a record again in its native session. It opens a background tab in the
worktree of the record and starts the Profile with its **current** settings (a changed model or
argument applies) and the resume form of its runtime: `--resume <id>` for Claude Code, the
`codex resume` subcommand with the options after it and the ID last for Codex. A Codex resume
also gets `-c check_for_update_on_startup=false` before the arguments of the Profile, so its
update prompt does not hold the session back and a value in the Profile wins. The resume has
no prompt. The launch reuses the record: it keeps its `agent_id`, becomes live with the new
pane as `last_pane`, and writes `agent.resumed` with the caller as the actor. It does not
make a new record.

The command returns when the new pane hosts the agent of the record: the detector (for the
runtime of the record, with `exact` confidence) or the managed hook of the launch reports the
session ID of the record in that pane. The first idle screen is no proof. `--timeout` bounds
this wait (default 30 seconds); it is sent as `timeout_seconds`. The data is `agent_id`,
`pane` (`id`, and `handle` or `null`), `runtime`, `session_id`, and `profile` (`id`, `name`,
and `settings`, which is always `current`). Text output prints the record, the `pN` handle, the
session, and the Profile with "(current settings)".

Errors, in the order that Prowl checks them:

- `AGENTS_FAILED`: the coordination store is unavailable (as for `--gone`) or could not be read.
- `TARGET_NOT_UNIQUE`: more than one record starts with the given characters. The message names their IDs.
- `AGENT_NOT_FOUND`: no record has the ID, or starts with it when it has at least 4 characters.
- `AGENT_RESUME_UNSUPPORTED`: the runtime of the record has no resume form (every runtime
  except Claude Code, Codex, and the `prowl-stub` of Debug builds, which takes `--resume <id>`), or the
  agent is a member of a Mission. `details.reason` is then `mission-member`, and the message names the member and the
  [`mission assign`](mission.md) command that resumes it.
- An undo of the close brings the agent back in its old pane when its process did not stop. The record is `live`
  again with the same ID, and `agent.resumed` has the actor `app.undo-close`. A resume that still waits for the old
  process then ends with `live` and opens no pane. When the process ended before the undo, the reason of the gone
  record changes from `pane-closed` to `agent-exit`, without an event. The record of a member of a Mission, of a
  remote agent, and of an agent that Prowl did not detect before the close stays as it is.
- `AGENT_RESUME_REFUSED`, with `details.reason`: `session-unknown` (Prowl never knew the
  session with `exact` confidence), `live` (the process still runs or the roster still
  shows a live agent), `pane-live` (the last pane of a gone record hosts an agent again),
  `resuming` (another call resumes the same ID now and its pane is not open yet),
  `profile-deleted`, `runtime-changed` (the Profile now runs another runtime),
  `worktree-missing` (the worktree is gone, archived, archiving, or deleting), or
  `worktree-changed` (the path holds a worktree with another ID, root, or branch). A refusal
  opens no pane.
- `AGENT_RESUME_FAILED`, with `details.cause` and, when the launch opened one, `details.pane`
  (`id`, `handle`): `timeout`, `agent-exit` (the agent started and exited without the
  session), `pane-closed`, `store-failed`, or `launch-failed` (no pane). The record stays gone
  and the pane stays open, so the caller can `prowl read` it. Prowl does not try again. An agent
  that ends right after it reported its session, before the command returned, fails the same way.
  After `timeout`, Prowl still waits for the agent in that pane; see
  [Waiting resumes](#waiting-resumes).
- `AGENT_RESUME_FAILED` with the cause `suspended` identifies the stopped process and its
  open pane. See [Waiting resumes](#waiting-resumes).
- `AGENT_RESUME_FAILED` with the cause `dispatches-not-moved` is different: the agent runs in
  `details.pane` and its record is live, but the store failed for some of its dispatches, also
  after two more attempts. `details.dispatch_ids` lists them (absent when Prowl could not read
  the list). They stay `interrupted`, and the others moved. Do not resume the agent again: abandon
  these dispatches and give the work again.

On success, the interrupted plain dispatches whose binding names the record become pending in
the new pane, at the next assignment (`dispatch.resumed`); a dispatch that changed since the
call started, and a workflow step, stay as they are
([dispatch contract](agents-wait.md#interrupted-dispatches-and-resume)). The data does not list
them: wait on their IDs as before.

A record that is live while its pane has no agent (the agent ended before the detector first
saw it) ends as `gone` (`agent-exit`) first, and the resume goes on. The old process of the
agent can outlive its pane for a few seconds (Codex shuts down gracefully after a close). Before
it opens the new tab, the resume waits until the last local process that Prowl saw for the record
exits and the dispatches that the agent lost are settled (300 ms after the close, so an answer in
that window wins). This wait counts against `--timeout`; without an end in time the reason is `live`
and no pane opens. After the wait Prowl checks the last pane, the Profile, and the worktree again and
uses the Profile settings of that moment. An app from before
`agents resume` cannot decode the request and closes the connection (`TRANSPORT_FAILED`); a
success that is not a resume makes the CLI fail with `AGENTS_FAILED` and ask to update Prowl.

### Waiting resumes

The runtime can stop at a prompt that only a person can answer. So a call that ends with the cause
`timeout`, or that is cancelled, does not end the launch (docs-ai 103.025):

- When the pane reports the session of the record later, the record becomes live there and its
  interrupted dispatches move, as in a call that returns in time. `agent.resumed` and
  `dispatch.resumed` name the caller that opened the pane. Another session in the pane never counts.
- Until then the record is `gone`. The usual process checks for `--gone` still apply.
  The next `agents resume` for the ID, from any caller, waits for the same pane with its
  own `--timeout` and returns that pane. It ignores any Profile changes made during the wait.
  Once the record is live, the call returns `live` and `.data.agents[]` includes the `agent_id`.
- If Prowl verifies a suspended process in the waiting pane, `.data.suspended[]` lists the ID
  and PID and `--gone` omits the record. The waiting call returns `AGENT_RESUME_FAILED` with
  `details.cause` set to `suspended`, `details.pane` and a positive `details.pid`. The next call
  returns `AGENT_RESUME_REFUSED` with reason `live` and the PID at once. Before the detector
  or hook identifies the process, a stopped job can escape both checks.
- The wait ends when the pane closes or when the agent exits. The next call then waits for the exit of the last
  process that Prowl saw in that pane, and opens a new pane.
- The wait is in memory only. After a restart of the app, the record resumes in a new pane.

If the process just exited, the roster may briefly report `live` or `pane-live`.
Retry after it refreshes. A shell alone does not block a resume.

A suspended local process is refused immediately with reason `live`. A refusal identifying
the previous process includes its positive PID in the message and in optional `details.pid`.
The PID and start time must both match. An unverified foreground job in the last pane
also gives `live` without a PID. Bringing a job back with `fg` cannot reclaim a revoked
binding. End the previous process and run `agents resume` again.
The response schema is `#/$defs/agentsResumeResponse` (errors may carry
`#/$defs/agentsResumeErrorDetails`).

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
