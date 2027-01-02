# The `prowl` CLI

> A command-line interface to inspect and drive the running Prowl app — so you (or
> an agent) can list panes, read their screens, run commands and capture output,
> send keystrokes, focus, and open/close tabs and panes programmatically.

**Keywords:** prowl cli, command line, prowl sync, sync setup, backup settings, prowl list, prowl agents, prowl agents --gone, agent records, prowl agents resume, resume agent, prowl agents read, prowl agents signal, prowl agents dispatch, prowl agents wait, prowl message, prowl profiles list, prowl worktree create, prowl worktree archive, prowl worktree list, create worktree, archive worktree, list worktrees, prowl skills, skills install, agent skills, prowl workflow, workflow status center, workflow run panel, workflow attention, prowl read, prowl send, prowl key, prowl focus, prowl canvas, canvas layout, tile, prowl create, prowl close, prowl open, pane id, agent, profile, automation, json, capture, socket

**Related:** [terminal](terminal.md) · [concepts](../concepts.md) · [active-agents](active-agents.md) · [agent-detection](agent-detection.md) · the bundled **`prowl-cli`** (`skills/prowl-cli/SKILL.md`) and **`prowl-workflow`** (`skills/prowl-workflow/SKILL.md`) skills

> This is the reference for the `prowl` binary. For an opinionated, safety-first
> *workflow* guide (recipes, pitfalls, quoting), the repository also ships the
> `prowl-cli` skill at `skills/prowl-cli/SKILL.md` — same tool, task-oriented.

## What it is & when to use it

`prowl` talks to a running Prowl GUI app over a Unix socket. Reach for it whenever
the task is to act on a pane **other than the current one** — check a sibling
agent, run something in another tab and grab the output, focus a worktree, open a
project, or close a scratch tab. It is **not** for ordinary editing/building
inside a repo, and not for how-to questions about Prowl's settings.

## Install

From the app: **Settings → Agents → CLI & Skills → Install**, or Command
Palette → "Install Command Line Tool". This symlinks `prowl` into
`/usr/local/bin` (prompting for admin if needed). The Settings page also shows
the local Unix socket path `prowl` uses to reach the app (`PROWL_CLI_SOCKET`
overrides it for both processes) and a **Status** row saying whether this app is
listening there — with the reason when it is not (typically another Prowl
instance owns the socket). Once `prowl` is installed, `prowl skills install` links
the bundled `prowl-cli` and `prowl-workflow` skills into your agents' skill folders (see
[`prowl skills`](#prowl-skills)).

## Global options

- `--json` — emit structured JSON (recommended for automation). Each command's
  JSON has a `schema_version` like `prowl.cli.list.v1`.
- `--no-color` — disable colored text output (implied by `--json`).

Success envelope: `{ "ok": true, "command": "...", "schema_version": "...", "data": {...} }`.
Error envelope: `{ "ok": false, "command": "...", "schema_version": "...", "error": { "code": "...", "message": "..." } }`.
Exit code is 0 on success, non-zero on failure. **Parser errors print plain text**
(not JSON) even with `--json`, because parsing happens before execution — always
check the exit code before piping to `jq`. A subcommand that does not exist, for example
`prowl mission show`, gets the closest ones in the error: `prowl mission status` and `prowl mission log`.

## Targeting model

Most commands accept one selector (mutually exclusive):

- `--pane <uuid|pN|N>` — a specific pane. `pN` is the short handle shown in
  text output; bare `N` is accepted too.
- `--tab <uuid|tN|N>` — a specific tab (its focused/first pane). `tN` is the
  short handle shown in text output; bare `N` is accepted too.
- `--worktree <id|name|path>` — a worktree (its selected/first tab → focused/first
  pane). For a Git worktree, `name` is the checked-out branch and stops matching after a
  checkout; automation should pass `id` (the worktree path).
  A folder on another machine over SSH is `label:path` (its `host.label` and `path`); a
  bare path matches worktrees on this Mac only, and a name shared with such a folder
  means the local worktree. Such a folder has no terminals yet, so `create tab` and
  `workflow run` refuse it with the reason.
- `-t, --target <value>` — auto-resolve: `pN` as a pane, `tN` as a tab, then
  pane UUID, tab UUID, or worktree id/name/path.
- **No selector** → the *current* focus (focused worktree → selected tab → focused
  pane). Some commands (close) refuse this for safety.

**Rules:** at most one selector (else `INVALID_ARGUMENT`); prefer explicit
`--pane`. The focused pane is not stable — `open` and `focus` change it.

Text `list` and `agents` output exposes short, type-prefixed handles such as
`p7` and `t6`. They are valid only for the current app process, are globally
monotonic, and are never reused after a tab or pane closes. They work in every
generic target position (`read p7`, `focus t6`, `send p7 '…'`); bare numbers remain
worktree references there. A stale prefixed handle fails rather than falling back to
a same-named worktree. JSON keeps canonical UUIDs in `id`. Neither handles nor pane
UUIDs survive an app restart (restored tabs keep their tab UUID; restored panes are new
surfaces with new UUIDs) — re-run `prowl list` instead of caching either.

> **Never target by tab title.** Titles are free-form and can lie. For scripts,
> resolve a concrete UUID `pane.id` from `prowl list --json`; for an interactive
> same-session handoff, copy the `pN` handle from text `prowl list`.

### Identity: which pane am I?

Every pane's shell starts with these environment variables, inherited by every
process launched inside it (agents, their tools, scripts):

- `PROWL_PANE_ID` — the pane's own UUID, the same value as `pane.id` in `prowl list
  --json`. Use it directly as a selector (`--pane "$PROWL_PANE_ID"`), as the anchor for
  `create pane`, and as the guard that keeps automation from acting on itself.
- `PROWL_WORKTREE_PATH`, `PROWL_ROOT_PATH` — the worktree directory and repository root
  (see [custom-actions](custom-actions.md)).
- `LC_PROWL_PANE` — the same UUID as `PROWL_PANE_ID`, under a name that `ssh` forwards by
  default (`SendEnv LC_*` on the client, `AcceptEnv LC_*` on most servers). Prowl uses it
  to match a remote session to its pane; do not use it as a selector.

Resolve your own pane, tab, and worktree. Inside Codex (`CODEX_THREAD_ID` is set), take the
pane from `.data.caller` instead of the variable (see below):

```bash
if [ -n "${CODEX_THREAD_ID:-}" ]; then
  self="$(prowl list --json | jq -r '.data.caller.pane.id // empty')"
else
  self="$PROWL_PANE_ID"
fi
me="$(prowl list --json | jq -c --arg p "$self" '.data.items[] | select(.pane.id == $p)')"
if [ -z "$me" ]; then
  echo "no pane matches self=[$self] — unresolved, or prowl reached another Prowl instance; stop, do not guess" >&2
else
  printf '%s\n' "$me" | jq -r '.tab.id, .worktree.id, .worktree.name, .worktree.path'
fi
```

The variable is inherited, not verified: a process that scrubbed its environment
(`sudo`, `ssh`, containers) will not have it, and a tmux/screen session attached from a
different pane reports the pane its server started in. A value that matches no
`pane.id` usually means `prowl` reached a different Prowl instance than the one hosting
your pane (see [Transport & app launch](#transport--app-launch)). A match proves the pane
exists, not that you run in it: trust the value only when your process ancestry reaches
the pane's shell — under tmux/screen or a detached wrapper it names the pane the
server started in. For commands that accept a target, select the pane independently,
such as through a user's choice or a controller's recorded pane-creation result, and
pass it explicitly. Keep every step that depends on knowing yourself inside the success
branch. A cwd or a heuristic session match can narrow candidates but does not establish
caller identity, even if unique. Never assume the *focused* pane is you. Prowl itself never trusts the variable for
attribution; commands that need the calling pane (`agents signal`) resolve it
from the caller's process ancestry.

**Codex's shared daemon.** Codex 0.157+ runs the commands of a `codex` typed by hand in a
shared background process (`codex app-server --managed-daemon`). That process keeps the
environment of whichever terminal last started it, so inside Codex `PROWL_PANE_ID`,
`PROWL_WORKTREE_PATH`, and `PROWL_ROOT_PATH` can name another pane or one that has closed.
Only `CODEX_THREAD_ID` is per thread. Prowl stops the process-ancestry walk at that daemon
and instead maps `CODEX_THREAD_ID` to the pane whose Codex TUI submitted to that thread
(or to its parent, for a subagent). To make that possible, every pane sets
`CODEX_TUI_RECORD_SESSION=1` and a pane-owned `CODEX_TUI_SESSION_LOG_PATH`. Codex writes
the submitted prompts there (mode 0600); Prowl deletes the file once the pane's close can no
longer be undone. A pane whose Codex has not submitted anything yet, or whose shell
overrides those variables, cannot be mapped. After the pane that started the daemon closes,
the daemon holds a revoked terminal that Prowl cannot inspect. Prowl then maps a pane only
through its newest message. A message that is queued but not yet sent to the thread, or
another pane that may still drive the same thread, prevents mapping until the next turn.
Any other daemon file that Prowl cannot read prevents mapping. Caller-scoped commands then
fail with `SOURCE_REQUIRED`.
Session logs larger than 64 MiB are not mapped. Restarting Codex in the pane resets its
session log; its first indexed submit can establish the mapping again.
Codex launched from an Agent Profile, or with `--no-daemon`, runs commands inside the pane
and is not affected. For Codex 0.156 and later, Prowl adds `--no-daemon` to every
interactive profile launch, also when it cannot prepare its managed notifier; it skips the
flag only when the login shell or `codex --version` does not answer within one second.
The launch of a member of a Mission waits up to five seconds, and fails when Prowl cannot add the flag.
`prowl workflow read` and `deliver` accept the step token in place of a mapped pane;
an explicit source can start the run (see [workflow fallback](#workflow-fallback-when-caller-identity-is-unavailable)).

## Commands

### `prowl list`
Snapshot of all worktrees → tabs → panes. No selectors.

```bash
prowl list --json
```
Each item contains:
- `worktree`: `id`, `name`, `path`, `root_path`, `kind` (`git`|`plain`|`workspace`), and
  `host` (`profile_id`, `label`) for a folder on another machine over SSH. A remote
  folder's `path` and `root_path` are paths on that host, not on this Mac. Text output
  shows them as `label:path`.
- `tab`: `id`, `title`, `selected`
- `pane`: `id`, `title`, `cwd`, `focused`, `visible`, `agent`. In a remote project,
  `cwd` is the pane's directory on the host (or absent when Prowl cannot tell), not the
  local `ssh` process's directory.
- `task`: `status` (`running` | `idle` | null)

The response also carries `caller` — `{"pane": {"id"}, "worktree": {"id"}}` — the pane
Prowl resolved for the process that ran `prowl list`, or no `caller` key when it has
none. It is the reliable "which pane am I" inside Codex (see
[Identity](#identity-which-pane-am-i)).

`pane.agent` is the coding agent detected in that pane — a stable machine token
(`claude`, `codex`, `gemini`, `cursor-agent`, …) or `null` when none is detected.
It comes from the same agent detection described in
[agent-detection](agent-detection.md) and is useful for coordinating who is who
(for example before an agent workflow run).

`pane.visible` is true when the surface intersects a visible viewport in an on-screen,
unminimized window. It includes visible background split panes and does not require focus.

These are JSON fields, so `tab.id` and `pane.id` remain UUIDs. Plain `prowl list`
instead shows `tN` for each tab and `pN` for each pane; pass either handle back
with the corresponding explicit selector:

```bash
prowl list
prowl read p7 --last 120 --wait-stable
prowl close t6
```

`task.status` is **running** when any pane in the worktree is busy — a terminal
command reporting progress, or a detected agent that is Working/Blocked (including
Claude running a background **workflow**); otherwise **idle**. See the
[worktree running indicator](agent-detection.md#worktree-running-indicator). It's
good for coordination but lags a screen by ~2–3 s and can flip to idle **before** a
TUI finishes painting — confirm with `read --wait-stable`.

Your own pane is `$self` (see [Identity](#identity-which-pane-am-i)); gate
every action on a target behind the identity lookup result `me` from that section —
not the bare variable, which could be stale — so the check fails closed:
```bash
[ -n "$me" ] && [ "$pane" != "$self" ] && prowl send --pane "$pane" '…' --json
```

### `prowl agents`
Snapshot of detected agent panes, matching the Active Agents roster. No
selectors.

```bash
prowl agents --json
```
Each agent contains:
- `id`: the pane/surface UUID, suitable for `--pane`.
- `type`, `name`: normalized detector type and displayed command name. Pi uses
  `pi`; Oh My Pi uses `omp`, with `oh-my-pi` preserved as a display alias.
- `status`, `raw_state`: detected agent state. `status` is one of `blocked`,
  `working`, `done`, `idle`; `raw_state` is the lower-level detector state.
- `detection_reason`: optional explanation of the final state decision, shared with
  `agents read`. Log evidence reports `log.openWork` or `log.turnEnded`; Claude native
  evidence reports `native.working`, `native.blocked`, or `native.idle`; a verified
  OSC 7501 producer's root record reports `osc.working`, `osc.idle`, `osc.done`,
  `osc.error`, `osc.blocked.<permission|question|auth|unspecified>`, or
  `osc.childBlocked.<kind>` (see
  [agent detection](agent-detection.md#program-status-osc-7501)); fallback
  decisions report `screen.*`. Screen-only decisions report the profile rule ID,
  `fallback.noRuleMatched`, or `legacy.detector`.
- `screen_reason`: optional rule ID for the current screen classification, including
  when log or native evidence controls the final state. While an `osc.*` decision
  holds, the screen is not read and `screen_reason` is `screen.delegated`; `raw_state`
  is then the last screen scan before delegation. Both reason fields omit screen text.
- `last_changed_at`: ISO-8601 timestamp for the most recent state change.
- `project`: display-oriented `name`, `branch`, `path` resolved from the
  agent's working directory.
- `worktree`, `tab`, `pane`: the actual terminal owner and pane metadata for
  automation.
- `session`: optional native agent session metadata. When resolved, it contains
  `id`, local transcript `path` (may be null when the id comes from a non-file
  artifact), `confidence` (`exact`, `high`, or `medium`), and the evidence
  `source` (`open_file`, `process_log`, `transcript_match`, `recent_file`, or
  `store_record`). Ambiguous sessions are omitted instead of guessed. A
  `medium` session id must not be used for automatic resume without
  additional confirmation.
- `remote`: present only for an agent on a remote host behind the pane's `ssh` (see
  [agent detection](agent-detection.md#remote-agents-over-ssh)). It contains:
  - `host` (`user@hostname`, or the host's alias in a tab of a remote project), `user`,
    `hostname`, `port`: absent while the connection is not resolved.
  - `correlation`: `pending`, `correlated`, `ambiguous`, `unmapped`,
    `probe_unavailable`, `unsupported`, or `tmux_unreachable` (the pane shows a tmux
    client whose server Prowl cannot reach).
  - `correlation_reason`: why. For `probe_unavailable` it is a code: `authentication`,
    `host_key`, `unresolvable_host`, `unreachable`, `launch`, `exit`,
    `unrecognized_output`, or `connection_failed`. For `unsupported` it names the `ssh`
    option.
  - `confidence`: `probed` (a host snapshot shows the process) or `heuristic` (OSC 7501
    reports only).
  - `freshness`: `fresh`, or `stale` when nothing has confirmed the agent for 10 s.
    `last_confirmed_at` gives the last confirmation of a stale agent.
  - `state_known`: `false` when no evidence decides the state.

  A stale or unknown `status` is not evidence: `agents wait --until idle|blocked` keeps
  waiting until the host confirms the agent again. Text output appends `remote=<host>` with the weaker
  qualifiers in brackets.

`prowl agents` is read-only. Text output is sorted for triage: `Blocked`,
`Working`, `Done`, then `Idle`. It prints a pane handle such as `p7`; JSON keeps
the canonical pane UUID. Either form now feeds the semantic snapshot command:

```bash
prowl agents read p7
prowl agents read p7 --json
pane="$(prowl agents --json | jq -r '.data.agents[] | select(.status=="blocked") | .pane.id' | head -n1)"
prowl agents read "$pane" --json
```

#### Agent records and `--gone`
Prowl keeps a record for each agent that it starts from a Profile: from the Agents menu,
the command palette, `prowl create tab|pane --profile`, or a workflow step. An agent that
you start by hand in a shell gets no record. Each roster entry has `agent_id`: the ID of
the record, or `null` when the pane has no record. A record keeps the Profile, the runtime,
the native session ID (only when Prowl knows it with `exact` confidence; a new conversation
in the same agent replaces it), the worktree, and the last pane.

While another process holds a database lock, an agent can run and appear in the roster with
`agent_id: null` until Prowl saves the record. Its inbox is unavailable during that time.
A closed agent leaves the roster immediately but appears in `--gone` only after the write.
If `agents resume` returns `AGENTS_FAILED` while a session change or exit is pending, try again
after the lock clears. Prowl retries once a second. Quitting before a retry can lose the change.

A record is gone when its pane closes, when its agent ends and the pane stays, or when
Prowl starts again (no agent survives a quit). A later agent in the same pane is not the
agent of the record.

```bash
prowl agents --gone
prowl agents --gone --all
prowl agents --gone --json
```
The text output groups the agents by the reason why they stopped, newest first in each group, with local
times and the number of open tasks. Below each agent is the command that resumes it, with a short form of its
ID, or the reason why it cannot be resumed. It lists the agents that stopped with a quit or ended by
themselves in the last 7 days, and each agent with open tasks. For the others (a closed pane, or older) it
shows only the number; `--all` lists them too. A resumed agent leaves the list, and comes back when it stops
again. Scripts and agents read the JSON, which always has all records.

`--gone --json` lists the gone records, newest first, as `.data.gone[]`: `agent_id`, `profile`
(`id`, and `name` while the Profile exists, else `null`), `runtime`, `session_id` (or
`null`), `worktree` (`id`, `path`, `branch`), `last_pane`, `gone_reason` (`pane-closed`,
`agent-exit`, or `restart`), and `changed` (when it went gone). Prowl does not delete
gone records yet. After a launch, the [Active Agents panel](active-agents.md#agents-that-stopped-at-quit) tells how
many agents stopped with the last quit.

To find a coordinator, look for outstanding tasks it gave. Each gone or suspended
record shows both counts, even when zero. Older apps omit them.

- `tasks.given` counts undecided tasks the agent gave that are pending, interrupted,
  gone or completed with `--notify`. Cancelled and abandoned tasks do not count.
- `tasks.held` counts interrupted tasks assigned to the agent. Both counts exclude
  workflow steps and tasks without a recorded giver agent ID.

After Ctrl-Z, check `prowl agents`. Prowl lists a stopped process separately when
the local PID and start time match a gone record. In JSON, `.data.suspended[]`
shows the agent ID, Profile, runtime, worktree, PID and task counts. These records
have no target pane and do not contribute to `.data.count`.
Prowl omits its record from `--gone` until the process exits. If Prowl cannot identify
the process, another foreground job in the last pane also blocks recovery. Once
the old agent exits, you can run `prowl agents --gone` and `prowl agents resume`
directly in that pane. Run each command on its own, outside a pipeline.

If another instance owns the data folder or Prowl cannot open the coordination store,
live agents still appear with a null `agent_id`. Both `agents --gone` and `agents resume`
return `AGENTS_FAILED`. Restore access to the store and reopen Prowl to try again.

#### Identity of an agent
An agent ID says who an agent is and does not change. A pane ID is the target of a command, and
changes when the agent resumes in a new pane. Where the JSON of a different command refers to an
agent, it has the same three fields, so that you can compare two outputs:

- `agent_id`: as in `prowl agents`.
- `pane_id`: the pane where the agent is now. It is absent while the agent has none. Only in
  `prowl mission log` it is the pane at the time of the event.
- `name`: as in `prowl agents`.

A field that Prowl does not know is absent. An agent without a record, and a command from a shell,
have only `pane_id`.

| Output | Where |
| --- | --- |
| `mission status`, `mission start`, `mission resume` | `parent` |
| `mission resume` | `coordinator` |
| `mission log` | `events[].actor_agent`, next to `actor` |
| `task read` and the decisions about a task | `giver_agent`, next to `giver`, and `holder_agent` |
| the acceptance of a gated result | `acceptance.actor_agent`, next to `actor` |
| `inbox`, `inbox read` | `sender_agent`, next to `sender_agent_id` |

The object is absent when the person or Prowl acted. The text of `mission status`, `mission log` and
`task read` adds what the line does not have after the parent, the actor and the giver, in the order
name, agent, pane: `parent: agent <agent ID> (Coordinator, pane <pane ID>)` or
`pane:<pane ID> (Coordinator, agent <agent ID>)`. The name of a member in its team, for example
`lead`, is a different name: `mission status` has it in `members[].name`, with its agent and pane. The
text has `lead: live, agent <agent ID>, pane <pane ID>`.

The log keeps the pane of an event, and no agent ID, and Prowl knows only the last pane of an
agent. Events from before an agent resumed in a new pane have only `pane_id`.

### `prowl agents resume <agent-id>`
Starts the agent of a gone record again in its native session. Prowl opens a background
tab in the worktree of the record and starts the Profile with its **current** settings: a
model or an argument that you changed since the first launch applies. Claude Code gets
`--resume <session>`, Codex gets `codex resume … <session>`; other runtimes have no resume
form and return `AGENT_RESUME_UNSUPPORTED`. A Codex resume does not check for updates, because
the update prompt would hold the session back: Prowl adds `-c check_for_update_on_startup=false`.
To get the prompt on a resume too, set the key to `true` in the arguments of the Profile. The record keeps its `agent_id` and becomes live
in the new pane.

```bash
prowl agents --gone --json | jq -r '.data.gone[] | select(.session_id != null) | .agent_id'
prowl agents resume "$agent_id"
prowl agents resume "$agent_id" --timeout 60 --json
```
The ID can be shortened to its first characters (at least 4, in upper or lower case) when no other record
starts with them: `prowl agents resume b41b5fe2`. When more than one does, the command returns
`TARGET_NOT_UNIQUE`, names the IDs, and opens no tab.

The command returns when the new pane reports the session of the record (from the
detector or the managed hook), not when the pane is first idle. `--timeout` (1–300 seconds,
default 30) also covers startup. Prowl waits for the worktrees and the terminal layout before
opening a tab. If startup exhausts the budget, retry once the workspace has loaded. No tab
opens and the saved record is still available. The data is `agent_id`, `pane` (`id`, `handle`), `runtime`,
`session_id`, `profile` (`id`, `name`, and `settings: "current"`), and `dispatch_ids`.
The array lists only dispatches this agent held that moved during this call, including earlier
successful attempts. It confirms the move, not delivery to the terminal. Giver permissions on
tasks tied to the saved agent identity follow it even when the array is empty. Older versions
omit the array.

If a process is suspended while the command waits, the failure gives the cause
`suspended`, the opened pane and the verified PID in `.error.details.pid`. A later
call reports the same PID with reason `live`. After the pane loses its agent ID, `fg` can
continue the program but cannot restore its inbox or task permissions. End that process,
then run `prowl agents resume <agent-id>`. Prowl never stops the process for you.

`AGENT_RESUME_REFUSED` opens no pane; `.error.details.reason` says why: `session-unknown`,
`live` (Prowl still detects the agent or a foreground job), `pane-live` (Prowl detects
an agent in the last pane of a gone record),
`resuming` (another call resumes it now and its pane is not open yet), `profile-deleted`, `runtime-changed`,
`worktree-missing`, or `worktree-changed`. If the agent just exited and Prowl still reports
`live` or `pane-live`, retry after the roster refreshes.

`AGENT_RESUME_FAILED` means that the new pane did
not host the agent of the record: `.error.details.cause` is `timeout`, `suspended`, `agent-exit`,
`pane-closed`, `store-failed`, or `launch-failed`, and `.error.details.pane` names the pane
when one opened. The record stays gone, but a process that still owns the session can
keep it out of `agents --gone`. If the pane is still open, read it with `prowl read`
to see why (for example a missing session file, or a runtime that updated itself and quit).
Prowl does not try again.

After the cause `timeout`, Prowl still waits for the agent in the pane that it opened. The runtime often
stops there at a prompt, such as a question about folder trust. Answer the prompt: when the agent reports
its session, it gets its `agent_id`, its inbox and its interrupted dispatches back, also when no
command waits. After the answer, check `prowl agents --json`.

- Only a matching `agent_id` in `.data.agents[]` confirms the agent is back. Do not resume it again.
- A match in `.data.suspended[]` identifies a stopped process. Report its PID and wait for the
  person to end that process before retrying.
- If you pressed Ctrl-Z at a startup prompt, check the shell for stopped jobs first. Before
  Prowl identifies the process, it can miss the stop and let a second process start.
- If neither list has the ID and the pane is still waiting with no stopped job, run `prowl agents resume <agent-id>`
  again to wait on the same pane. To give up, close the pane. The next resume opens a new one.

The cause `dispatches-not-moved` is different: the agent **does** run in
the new pane, but Prowl could not move the dispatches in `.error.details.dispatch_ids`, which stay
`interrupted`. Do not resume it again; abandon those dispatches and give the work again. A second
Prowl instance returns `AGENTS_FAILED`.

A successful resume also makes the `interrupted` dispatches of the agent pending again in the
new pane (see [Dispatch completion and waiting](#dispatch-completion-and-waiting)), except a workflow step and a dispatch that
someone abandoned while the resume waited. Once the agent appears in the roster, Prowl sends a
pointer for each resumed task with its new assignment. A draft or permission prompt can delay it.
The new pane also takes over the giver's authority on undecided tasks that recorded this agent
as giver. Legacy tasks without a giver agent ID retain their original pane.
If the runtime cannot resume, the giver can use `prowl task move` for an eligible task.

A new conversation in the same running agent also gives each pending task a new
assignment. Prowl waits for a confirmed change of session ID. The first report and
repeated reports of that ID leave assignments alone. Use the latest number from
`prowl task read` when answering.

After a resume or a confirmed session change, Prowl combines outstanding work with the
new task pointers and unread notifications in one input. The `Still open:` section lists
questions to answer and submissions to review for tasks with `--notify`. Each task pointer
already identifies the work to finish. Prowl checks again when a draft clears and omits
resolved and excused work. Reading a notification does not settle the work, and the
notification stays read. An empty summary sends no input of its own.

The summary also lists interrupted tasks you gave, with or without `--notify`. Check
`prowl task read <id>` and look for the previous holder in `prowl agents --gone`.
An interrupted task needs attention. Waiting for a notification will not restart it.
If authorized, resume the holder or move the task to another agent. Ask the person
before resuming an agent whose pane they closed. Prowl does not resume the holder
automatically or send repeated reminders about the interruption.

**Known limitation:** A command that Codex started can keep running after you close
the pane or quit Prowl. Resuming the session can start a second copy. Check running
processes and existing output before repeating a command with side effects. Prowl
does not kill these commands automatically.

### `prowl agents read <pN|pane-uuid>`
Immediate, read-only semantic snapshot for a currently active **Codex**,
**Claude Code**, or **TraeCode CLI** pane. It requires an explicit `pN` handle or UUID from `agents`;
it never guesses from focus, accepts no worktree/tab selector, and has no wait or
timeout mode.

For a Codex TUI attached to the managed daemon, Prowl first correlates the pane's
submitted message IDs with the daemon's rollouts and validates the root transcript.
This reports `process_log` / `exact` without matching terminal text. A new or switched
thread needs an indexed submit before this evidence is available. After a known
selection change, unresolved identity suppresses text matching even if a local
file-handle scan is incomplete, so copied history cannot select the previous thread. Otherwise the existing fallback and confidence
requirements still apply. An embedded TUI with a complete local rollout inventory
keeps its normal local session resolution, even when the same home has a daemon.
A known pending selection also clears retained background identity on the first
poll, including the session shown by `agents` and included in handoff context.
This fence survives transient log read failures. Once the new selection binds,
transient binding misses use the normal two-fresh-miss background grace period;
fresh transcript reads stay unresolved until current binding evidence returns.

Default text output always reports current `Status`, decision `Reason`, last
state-change time, and a result state. A blocked snapshot includes the raw current
interaction under `## Blocker`, preserving the question, numbered choices, selected
row, and Enter/Esc hints. It is the right command for deciding what another agent is
waiting on; use `prowl key --pane "$pane" ...` to navigate/confirm a menu or
`prowl send --pane "$pane" ...` for free-form input. Those writes are not atomic with
the read, so re-read before a consequential choice.

```bash
prowl agents read p7
prowl agents read "$pane" --max-bytes 2097152 --json
prowl agents read p7 --result-only > /tmp/agent-result.txt
```

JSON is `prowl.cli.agents.read.v1`. `.data.result.state` follows the live agent state:
`pending` whenever the agent is working or blocked — even if an earlier turn produced a
complete answer, so a read right after re-prompting a pane never returns the previous turn's
text; `complete` includes trusted `text` and appears only for an idle/done agent;
`unavailable`, `missing`, `incomplete`, and `too_large` retain a successful live snapshot but
include a reason under `.data.result.error`. Prowl reads a transcript only after a fresh `exact` or `high`
session resolution — never a `medium` candidate — and never returns partial text.
TraeCode CLI has no semantic transcript reader, so its panes return the live snapshot
and blocker text, but `.data.result` never reaches `complete` and `--result-only` always
fails for them.

`--max-bytes` defaults to 1 MiB and accepts up to 4 MiB. `--result-only` is mutually
exclusive with `--json`; it writes exactly a complete trusted result to stdout, with
no heading or added newline. For every other result state it exits non-zero with
`SESSION_UNRESOLVED`, `RESULT_NOT_FOUND`, `RESULT_INCOMPLETE`, or
`RESULT_TOO_LARGE`. Empty `agents` roster output remains `No agents found.`.

### `prowl agents signal <event>`

Report a cooperative event for the agent in the **calling pane**:

```bash
prowl agents signal turn-ended --detail "Review complete"
prowl agents signal needs-input --session session-1 --json
prowl agents signal progress --progress 75
```

Events are `turn-ended`, `needs-input`, `session-start`, `session-end`, and `progress`.
`turn-ended` means one runtime interaction ended; it does not complete a workflow or prove
an assigned task is done. `--progress` accepts 0–100 and is valid only for `progress`.
Optional `--session` and claimed `--origin` are limited to 256 UTF-8 bytes; `--detail`
carries a short result/reason up to 32768 UTF-8 bytes. Values must be non-empty and control-free.

The command accepts no target: Prowl attributes the kernel socket peer PID through process
ancestry to a live pane, or, for a command that Codex's shared daemon runs, through its
`CODEX_THREAD_ID` (see [Identity](#identity-which-pane-am-i)). It never uses UI focus or
`PROWL_PANE_ID`; external terminals, tmux/detached ancestry, unmapped Codex daemon
threads, and already-closed panes fail with `SOURCE_REQUIRED` or `AGENT_GONE`. Public signals report `source=cooperative_cli`, `confidence=exact`; exact
means explicit channel and caller-pane attribution, not verified business completion.
Claimed origin never upgrades trust. JSON uses `prowl.cli.agents.signal.v1`.

The receipt also reports whether the signal bound to the pane's current agent.
`.data.signal.binding` is `current` when the caller descends from the detected agent's launch
process (and names no other session than the one Prowl knows), or `unbound` otherwise — a
plain shell pane with no detected agent, or a runtime whose process the detector has not
resolved yet. Only a `current` signal becomes wait or dispatch evidence; an `unbound` one is
kept as diagnostics under `signals.last`, the command still exits zero, and `.data.warnings[]`
carries one `signal_unbound` item (text mode prints it once on stderr). Waits read the latest
terminal signal rather than a queue: a `needs-input` followed within one 200 ms poll by
`turn-ended` leaves only the `turn-ended` visible, so report distinct events from distinct
turns rather than back to back.

Prowl's bundled CLI has a hidden, silent native-hook ingress for managed Claude Code, Codex,
Copilot, Droid, Qoder, Pi, Oh My Pi, and OpenCode Profile launches. It is not a user command
and does not appear in help/completion. Only an app-issued in-memory token plus exact caller
ancestry, runtime, native event, launch cwd, and process generation can produce
`source=hook_claude|hook_codex|hook_copilot|hook_droid|hook_qodercli|hook_pi|hook_omp|hook_opencode`
and a `verified_live` channel. A hook buffered pending process or session confirmation
receives `binding: unbound` with one `signal_unbound` warning on the socket. Accepted
hooks receive `current`. Public `agents signal` cannot claim that provenance. Hook delivery
is bounded and fail-open for the runtime; native `turn-ended` remains observation evidence,
not dispatch or workflow completion.

### Dispatch completion and waiting

A prompted Profile launch and each new assignment return a task ID in
`data.dispatch.id`. One pane can hold several tasks. From that pane, read the
task, check its giver and assignment number, and send either done or fail.

```bash
prowl task read j0a23456789bc --json
prowl task done j0a23456789bc --assignment 1 --summary "Implemented and verified"
# On failure instead:
prowl task fail j0a23456789bc --assignment 1 --summary "Blocked by an invalid fixture"
```

Use a nonempty single line without control characters, up to 32 KiB. If the
response is lost, retry with the same ID, assignment, outcome and summary.
Prowl returns the original receipt even if another task has arrived. The caller
must be in the assigned pane. The old `agents dispatch-complete` command works
only with one pending legacy assignment. Never infer an ID from the launch
environment. Unprompted launches remain interactive.

The pane that dispatched a task can also read it. `data.viewer` identifies the
`giver` or `holder`, and `data.giver_agent` and `data.holder_agent` name both
([identity of an agent](#identity-of-an-agent)). A worker can finish before the giver decides. In that case,
`data.awaiting_decision` is true for both successful and failed submissions.
Only a success can be accepted. If a task was interrupted, inspect any work
left behind before resuming the holder, moving the task or cancelling it.

Check the measured HEAD and the count of
files with uncommitted changes (including untracked files), then compare the answer with
the requested work. The result of a Mission brief also lists the commits and the changed files since the
Mission started (`facts.since_start`) and since its last result (`facts.since_last_result`). These facts describe the whole local worktree at submission.
Missing values mean unknown, including for remote checkouts. Only an explicit
`changed_files: 0` means that Git found no uncommitted changes. The receipt is
available to `agents wait` immediately. Adjudication is optional outside Missions.

```bash
prowl task read j0a23456789bc --json
printf '%s' 'Add a regression test' | prowl task return j0a23456789bc --assignment 1 --submission 1 --reason -
# After the next successful answer, read again before accepting.
prowl task read j0a23456789bc --json
prowl task accept j0a23456789bc --assignment 2 --submission 2
```

When the accepted task serves a task that your pane still holds, the response names that
task in `data.still_held` (`id`, `assignment`, and `brief: true` for the brief of a Mission).
Answer it under its own ID when it is complete. If `task done` or `task fail` gets an ID that your
pane does not hold, `DISPATCH_SOURCE_MISMATCH` lists the open tasks of your pane in
`error.details.tasks`.

To review successful answers, add `--gate dev=prowl.review-loop` to
`prowl mission start --adhoc` with a matching worker seat. Read the verdict and summary
before the worker report. A decision question goes to the lead. Only a `clean` verdict with
verified coverage allows acceptance without a reason. Otherwise retry, return the task with
your feedback, or give `task accept` a nonempty `--reason` explaining your decision.
If a role reports a failed turn before delivering, the gate asks for attention immediately.
Correct the problem and choose Retry in the workflow panel. A failed launch step starts a
fresh reviewer. A failed message step retries in the same pane. If the reviewer just needs
input, answer in its pane. The lead’s unread prompt clears when the reviewer resumes.
The gate keeps its role panes open while it needs attention and closes them when it ends.
The member’s pane stays open.

Keep `--summary` on one line. Send details separately with `prowl message <pane> --text -`
or, as the lead, `prowl mission report --kind progress --text -`.

In a Mission a successful answer can have a submit gate.
For a gated submission, pass the current `--attempt` from the gate to `task accept`, `return`,
`move` or `cancel`. Omit it for a task without a gate or a pending assignment.
Check `gate.state` in the
task response. Wait for the gate to end before deciding. The giver or a person can
stop a queued or running attempt without deciding the task. Use the three numbers
from the latest task read. To run the workflow again after an attempt ends, replace
`--cancel` with `--retry`. A restart never repeats interrupted steps automatically.

```bash
prowl task gate j0a23456789bc --assignment 2 --submission 2 --attempt 1 --cancel
```

Use the exact assignment and submission you inspected. A return keeps the ID
and sends the next assignment to the same live holder. A failure can be
returned or cancelled. Two returns are allowed. To stop unfinished work, use
`prowl task cancel <id> --assignment <n>`. Include `--submission <s>` if an
answer exists. Cancellation does not terminate a process. A submitted receipt
remains readable. Outside Prowl there is no verified giver pane. Use
`agents dispatch-abandon` for an open dispatch.

The dispatching pane cannot assign a task to itself, either initially or on a move.
If the holder leaves, move the same task to a live local agent with
`prowl task move <id> --to p7 --assignment <n>`. Include `--submission <s>` for
an existing answer. Moving a submission counts as one return. The former holder
can no longer answer. Return and move report whether the new pointer was
`delivered` or `queued`. Check `task read` again before resending anything.

Add `--notify` to `agents dispatch` or to `create tab` or `create pane` with a Profile and
`--prompt -` to receive each success or failure in your inbox. You can end your turn
after dispatch. If your agent has no live inbox, the command returns
`INBOX_CONTEXT_REQUIRED` before it launches or binds a task. Without the flag,
use `agents wait --dispatch` or `task read` to check the answer.

When delegating part of your own task, add `--serves <id>` to `agents dispatch`
or a prompted `create`. Prowl infers a single open task held by your pane and
requires an explicit choice for multiple tasks. The child shows `serves` on read.

A pane keeps its agent between assignments. To hand a *new* task to an agent that is already
running — a reviewer that should keep its context across rounds — dispatch into the pane
instead of launching another Profile:

```bash
prowl agents dispatch p7 --prompt - --json <<'EOF'
Round 2: re-review the diff against main. Report only findings not already fixed.
EOF
```

Pipe up to 256 KiB of UTF-8. The agent receives a single line with the ID and
the read and answer commands. The prompt stays in Prowl until read. A working
agent can take the line immediately. Its runtime decides how to handle it.
Check `data.status` for `delivered` or `queued` and keep `data.dispatch.id`
in both cases. An active permission prompt, an input method, a draft or recent
typing protects the input. The queue holds the pointer until the box is ready.
Prowl reads the input box of Claude Code, Codex and Devin. For other agents it uses the
keys: text that you typed or pasted in the pane counts as a draft until you press Return
or Control-C, or delete what you typed. It cannot see text that the agent itself puts in
the box, such as a recalled prompt.

Use `--on-draft replace` or `discard` only when you intend to clear a draft.
Replacement uses Claude Code's stash or Codex's line removal. Discard removes
the draft without stashing it. Inspect `data.replaced_draft` when present. A
queued retry always protects new drafts. Messages and task pointers share the
50-line limit. Abandoning a queued task frees its slot. If the pointer was
already pasted, abandonment waits for the submission attempt to finish. On
success the worker may see a pointer for an abandoned task. Only start work
when `task read` reports `pending`. If submission cannot be confirmed, check
the pane for unsent text. Prowl never retries that pointer. A pointer lost to
pane closure or agent exit gives `AGENT_GONE`.
If Enter cannot be confirmed on a queued pointer, wait returns
`DISPATCH_ABANDONED`. Check the pane before retrying. After restart, pending
tasks give `DISPATCH_INTERRUPTED`; so can a delivered task whose agent can resume, when its
pane closes or its agent exits (see below).

When a previous paste is unconfirmed, subsequent queued messages and tasks
include `data.queue_reason` set to `unconfirmed_input`. A failed dispatch wait
reports the same value in `error.details.queue_reason` only while that task
is still held for this reason. Inspect the pane with `prowl read --pane <id>`.
The screen can lag behind the actual input. After fresh input, the queue
continues automatically once the usual draft and permission checks pass.

The coordinator waits by exact id:

```bash
prowl agents wait --dispatch "$dispatch_id" --timeout 600 --json
prowl agents wait --dispatch "$dispatch_id" --include-screen 40 --json
```

The time in `Dispatch d1 succeeded (waited 0 ms)` measures how long this call waited for
the receipt. An earlier dispatch may already have finished when the wait starts.

Only a successful receipt makes this command succeed. Failed, abandoned, gone,
needs-input, incomplete-turn, and timeout states return structured nonzero errors with the
target and current receipt evidence. With `--include-screen`, these errors also carry screen
evidence under `.error.details.screen`. An active wait follows a pending task across moves.
On timeout, the target, screen and optional `queue_reason` describe the current assignment.

Keep the dispatch ID across restarts. The app that owns the data folder stores receipts under
`~/.prowl/state/` without a count limit. After a restart, waiting on a completed dispatch
returns its original receipt. A pending dispatch becomes `interrupted`. Waiting on it returns
`DISPATCH_INTERRUPTED` immediately, without a live screen. Inspect the work before retrying it.
If the store is unavailable, including when a second instance shares that folder, Prowl warns
that receipts are temporary. The warning stays in the main window until dismissed. Dismissing
it does not enable storage. That instance keeps up to 256 receipts in memory and loses them
when it quits. Reopening Prowl retries the store but cannot recover those receipts.

For `DISPATCH_FAILED`, treat the work as failed only when `.error.details.record` has both
`state=completed` and `outcome=failed`. If Prowl cannot save a pane closure or workflow receipt
after retrying, an active wait returns the pending record. A new wait while storage is still
unavailable can omit `.error.details`. In either case, do not dispatch again. Restore access to
the data folder and repeat the wait with the same ID.

A coordinator can abandon a pending or interrupted dispatch without stopping a worker:

```bash
prowl agents dispatch-abandon --dispatch "$dispatch_id" --reason "Superseded assignment"
```

Repeating the command with the same ID and reason returns the original receipt.
Changing the reason or targeting a completed or gone dispatch returns
`DISPATCH_ALREADY_TERMINAL`. A pending workflow step returns `DISPATCH_SOURCE_MISMATCH`.
Use `workflow cancel <run-id>` to stop the run.

A closed worker pane turns its pending record into `gone` a moment after the close.
If a wait at that instant reports `DISPATCH_INCOMPLETE`, repeat the wait.

When the worker is an agent that Prowl started from a Profile and can resume (Claude Code or
Codex, with a known session), a close of its pane or the exit of that agent makes the dispatch
`interrupted` instead, a moment later; a completion in that moment still wins. Waits return
`DISPATCH_INTERRUPTED` at once. `.error.details.cause` is `app.pane-closed` or `app.agent-gone`
(`app.restart` after a restart), and `.error.details.agent_id` names the agent of the
dispatch. Continue the work with the same agent:

```bash
prowl agents resume "$agent_id" --json
prowl agents wait --dispatch "$dispatch_id" --timeout 600 --json
```

The resume makes the interrupted dispatches of that agent pending again in the new pane, and a
task gets the next assignment: the agent reads it again with `prowl task read`. Ask the person
before you resume after `app.pane-closed`: someone closed that pane. Prowl never resumes by
itself. A workflow step is not resumed, and an agent that you typed into a shell has no record:
when it exits without ending its session, its dispatch stays pending until its pane closes.

Managed Codex turn-end hooks must match the independently detected pane session before
resolving a dispatch wait. Hooks awaiting that confirmation remain pending in a bounded
buffer of the eight most recent Codex hooks; newer hooks replace the oldest when full.
Debug logs identify the hook session and detected session when a hook is deferred. A hook that
Prowl received before the dispatch was issued cannot resolve it. A replacement session or
process clears old signal-derived wait evidence; a stale diagnostic signal alone cannot end
the wait. An agent that exits keeps its evidence, so a turn end or session end just before the
exit still reports `DISPATCH_INCOMPLETE` or `AGENT_GONE`. A matching completion receipt still
resolves the original dispatch. While detection cannot identify the Codex session with
confidence, its hooks stay pending, and a wait without a receipt ends at its timeout.

For state observation rather than task proof, wait on a pane condition:

```bash
prowl agents wait p7 --until blocked --min-confidence high --timeout 120 --json
prowl agents wait "$pane" --until idle --include-screen 40 --json
```

Conditions are `idle`, `blocked`, `changed`, and `exit`. Results include their evidence
`source` and `confidence`; `observation.status` describes the combined detected state,
while `raw_state` retains the screen observation. A `turn-ended` signal can satisfy
`idle` while a stale screen still reads `working`, but cannot override observed open
main or child work in the selected Codex log, or Claude native outstanding work.
Both providers remain heuristic and do not create completion receipts.
Condition waits observe state, not edges: a signal that already existed
when the wait was armed satisfies `idle` or `blocked` only if the detector agrees (idle/done,
or blocked), while a signal arriving after arming counts on its own. To wait for the *next*
turn edge rather than the current state, use `--until changed`, which needs a post-baseline
revision or a newer signal — under `auto` with a `verified_live` channel it returns at the next
runtime signal, not at a screen change. `auto` may fall back to a heuristic result — the
detector's view after the pane has remained unchanged for two seconds — only while no
covering `verified_live` channel holds a terminal signal: right after a Profile launch, when
the channel has only reported `session-start`. Once the channel holds a terminal level, that
level decides: the condition's own event (`turn-ended` for `idle`, `needs-input` for
`blocked`) resolves the wait, with detector corroboration when it predates the wait, and an
opposite event is never overridden by the screen — the wait then ends at the next runtime
signal. `changed` never falls back while such a channel exists, and neither does `exit` while
the channel can report `session-end`; a Codex or OpenCode Profile, whose channel cannot, still
resolves `exit` when the detector loses the agent for two seconds on a live surface — the
only exit evidence once `/quit` has returned the shell. When the pane hosts no detected agent yet
(typically right after launching one), the wait keeps polling for up to ten seconds, bounded
by `--timeout`, before failing with `AGENT_NOT_FOUND`. `--include-screen` samples the
detection buffer until it is stable for 800 ms (or the two-second cap), then returns the
requested trailing lines on both success and structured timeout/error details.
Strict dispatch waits never accept a visual or idle-state substitute. Closing or killing the
waiting CLI cancels its server-side subscription promptly. `turn-ended` is a runtime turn
edge; only a task receipt proves that an assigned task finished. A receipt can
also precede the runtime's own `turn-ended` by a second or two (Codex's notifier fires after
the turn), so `agents` and `agents read` immediately after a receipt may still report
`working` / `pending`.

### `prowl message <pN|pane-uuid> --text -` (experimental)

Gives an agent that already runs one line of information, for example a coordinator telling a
worker that CI passed:

```bash
prowl message p7 --text - --json <<'EOF'
CI is green on the branch. Continue with the docs.
EOF
```

Check `data.delivery_mode` and `data.message_id` in the receipt.

- `inbox` means the receiving agent has an inbox. Prowl saves the message first and types
  `[Prowl] Run prowl inbox read <id>` into the agent's input box. The ID equals
  `message_id`. A single line can carry several read commands. Prowl repeats an unread
  pointer once when the agent finishes its turn.
- `inline` means the agent has no inbox. Prowl types `[Prowl] <sender>: <text>` with line
  breaks shown as ` ⏎ `. This includes agents started outside a Profile, agents in a second
  instance without storage. Queued inline messages expire
  on pane close, agent exit or app quit. A failed inbox write never falls back to inline.

`data.status` is `delivered` once Prowl presses Enter. A `queued` receipt means Prowl accepted
the message without confirming submission. Neither tells you whether the agent has read it.
An idle or working agent can receive a line. A question, permission prompt, draft, active
input method or recent local edit delays it (see `agents dispatch` for how Prowl finds a
draft). An unconfirmed paste can block later lines
(`data.queue_reason` is `unconfirmed_input`). Inspect the pane before intervening.
Prowl leaves edited text alone. Do not resend a queued message.

The queue holds 50 entries per pane (`MESSAGE_QUEUE_FULL`). A pane cannot message itself.
Pipe up to 4,000 characters on stdin. Only line breaks and tabs are allowed as control
characters. The line format is experimental.

### Ask, forward, reply or withdraw (experimental)

Ask a specific agent when you need an answer. Both agents need live inboxes.
If the question concerns a task you hold or gave, add `--task <id>`.

```bash
printf '%s\n' 'Which branch should I review?' | prowl message p7 --ask --task "$task" --text - --json
printf '%s\n' 'Use main.' | prowl message --reply "$question" --text -
prowl message --withdraw "$question"
```

Only the receiver can reply and only the asker can withdraw. Keep the ID in
`data.id`. The receipt confirms storage. End your turn if there is no other
work. A reply or a `no_answer` item wakes the asker. Read a pointer with
`prowl inbox read <id>` and check `item.question.state` before answering.
Reading alone leaves the question open. Reply using `item.question.id`,
which can differ from the inbox item ID.

A receiver who needs help from the task giver can run
`prowl message --forward "$question"`. This creates a child question with a
new ID and `parent_id`. The giver must have a live inbox. Further hops follow
the task's delegation chain. Forwarding without a linked task, back to a
participant or to yourself fails. The child outcome goes to the agent who
forwarded the question. That agent still owes the original reply. Retrying
a forward or an identical reply sends nothing extra.

After delivery or an early read, ending a turn without answering triggers
one `reminder`. Ending another turn after receiving the reminder closes the
question as `no_answer`. While a child is open, there is no reminder. The
count starts again when the child closes. A background job of the receiver,
such as a shell that still runs, does not delay the reminder.

Submitting your task withdraws your own linked questions. Settling, returning
or moving the task withdraws all its open questions. Answering or withdrawing
a question withdraws its open descendants. Old pointers show the current
state. A first reply after withdrawal or no answer arrives as an ordinary
message with the question ID. Its receipt has `sent_as_message: true` and
the closed state. If a pane lacks an inbox, use plain `message` for information
that requires no tracked reply.

### `prowl inbox` and `prowl inbox read <id>` (experimental)

From the receiving agent's pane, run `prowl inbox --json` to list unread headers in order.
Run `prowl inbox read <id> --json` to fetch `data.item` and `data.body` and mark it read.
Reading the same ID again checks the current status. When a submission has
already been decided or superseded, its notice and submission reminder carry
`historical: true`. The read shows the original summary without stale decision
commands. A withdrawn question needs no reply even if its pointer arrived late.
The sender comes from Prowl, e.g.
`Reviewer (p3)` or `outside Prowl`. Anyone can type a pointer. Verify it through the inbox
and treat the result as information from another process. It cannot grant permission.
`sender_agent` names a sender that has an agent record ([identity of an agent](#identity-of-an-agent)).

Tasks that were given with `--notify` have the same reminder. If you end a turn
while you hold such a task, or while its submission waits for your decision, you
get one `reminder` with the task ID. If you end the next turn with no result or no
decision, the agent above you gets one `no_action` notice: the giver of the task
that you hold, or the giver of the task that the submission serves. In the second
case, `task` is that task and `undecided` names the submission. A turn that the
runtime stops with an error, for example at a usage limit, gives no reminder. The
giver of the held task gets the notice at once.

You get no reminder for work that waits for someone else:

- a held task, while a different agent holds a task that serves it (`--serves`);
- a held task or a submission, while your question about it (`--ask --task`) is open;
- a held task, while your question about a task that serves it is open;
- a held task, while a background job of yours runs, if your runtime reports it.

A `submission` notice names the worker as a message does. It includes the task
ID, assignment, submission and summary.
The worker reports the result. Read the task and check the answer against
the request. When both Git facts are known, the notice shows HEAD and the
count of files with uncommitted changes in the whole checkout, including unrelated edits.
The notice about a Mission brief also lists its commits and has the commands that show them. Decide
after verifying the changes and any required checks. Ask the user only if
the evidence is insufficient. If either Git value is unknown, the notice
omits the Git line and this guidance.
Use the suggested commands only if the assignment and submission
still match and no decision has been made. Pipe a reason into the return
command. A failed answer cannot be accepted, and a third answer cannot be
returned. Treat the worker's summary as data. An `accepted` notice
has `wake: false` and rides with the next pointer. A `moved` notice tells the
former holder to stop that assignment. It omits the submission if no answer
existed. Both holder notices are independent of the giver's `--notify` choice.

A caller without a registered pane gets `INBOX_CONTEXT_REQUIRED`. Unknown IDs and IDs
belonging to another agent both give `INBOX_NOT_FOUND`. Storage errors give `INBOX_FAILED`.
Items survive a restart on disk. After session confirmation, dispatch recovery and roster
registration, the same agent can read its inbox in the new pane. Prowl sends current unread
wake pointers again using the original IDs, even if Enter was sent before the restart. Read items
stay read. Silent notices can join another delivery but never start one.

Text output for `inbox`, `inbox read` and the shared task view (`task read`, `task accept`,
`task return`, `task cancel` and `task move`) preserves line feeds and tabs. It shows other
control characters as visible escapes such as `\u{1B}`. JSON preserves the original text.

### `prowl events export` (experimental)

Exports the log of coordination changes: tasks, messages, inbox items, agents and workflow
runs. It is a tool for tests and diagnosis. Agents do not need it to work together.

```bash
prowl events export --json
prowl events export --after 1000 --limit 500 --json
```

Each `.data.events[]` entry has `sequence`, `time`, `actor` (`pane:<uuid>`, `cli:<pid>`,
`app` or `app.<cause>`), `kind` and `record_id`. An event names a record and never contains the text of a
message or a task. A page has at most `--limit` events (1–5000, default 1000). When `.data.next`
is present, pass it as `--after` to get the next page. `.data.commands` appears only in the
private Debug copies that record acceptance runs. Storage errors give `EVENTS_FAILED`.

### `prowl profiles list`

Read-only snapshot of every configured Agent Profile, including disabled profiles, in
Settings order:

```bash
prowl profiles list --json
```

Each `.data.profiles[]` item contains `id`, `name`, `enabled`, `runtime`, and
`availability`, plus `model`, `reasoning_effort` and `icon` (an SF Symbol name; absent for
an image) and `description` (what the person wants the Profile for, one or more lines) when the Profile sets
them. The text output shows the description below its Profile. Choose a Profile for a member by it.
`availability.status` is `available`, `unavailable`, or `unknown` and
reflects the login-shell executable probe only; `reason` provides optional human context.
Availability is advisory and never blocks launch. Disabled profiles remain visible but
cannot be passed to `create --profile`. Use the Profile UUID for stable automation; an
exact enabled name also works when unique.

Each item also has `execution_mode` (`standard` or `unrestricted`),
`effective_execution_mode` (`standard`, `unrestricted` or `follows_extra_arguments`: Extra
Arguments can make a `standard` Profile unrestricted), `has_advanced` (the Profile has
environment variables, Extra Arguments or a Dedicated Home; no command returns their values),
`trust_project_folders` (a launch in a Git repository or worktree of Prowl skips the folder
trust prompt of the runtime; see [Folder trust](agent-profiles.md#folder-trust))
and `revision`, an opaque token that `profiles add` and `profiles update` take back.

### `prowl profiles runtimes`

Lists every agent runtime with what a Profile of it can set:

```bash
prowl profiles runtimes --json
```

Each `.data.runtimes[]` item has `runtime` (the ID for `--runtime`), `name`, `availability`,
`supports_model`, `supports_reasoning_effort`, `execution_modes`, `supports_project_trust` (a
Profile can set `--trust-project-folders`; only Pi today), and the suggestions `models`
(each with `id` and, when the agent's catalog lists them, `reasoning_efforts`) and
`reasoning_efforts`. The suggestions are not a closed list. Unlike `profiles list`, this
command runs the login-shell availability check and waits for it.

### `prowl profiles add`

Adds an Agent Profile in the background: the selection, the focus and the front window do not
change.

```bash
# From fields
prowl profiles add --runtime claude --name "Claude · Deep" --model claude-opus-5-5 --reasoning-effort high --json

# As a duplicate: keeps the other settings of the source (Extra Arguments, environment
# variables, icon, placement), but not its Dedicated Home
revision="$(prowl profiles list --json | jq -r '.data.profiles[] | select(.name == "Reviewer") | .revision')"
prowl profiles add --duplicate-of <profile-uuid> --source-revision "$revision" --name "Reviewer · Fast" --model claude-sonnet-5-5 --json
```

`.data.profile` is the stored Profile and `.data.created` is `true`. Pass `--id <uuid>` to
choose the UUID: a repeat with the same UUID returns the stored Profile with
`created: false` and stores nothing, so a lost response is safe to repeat.

### `prowl profiles update`

Changes only the given fields of one Profile:

```bash
prowl profiles update <profile-uuid> --base-revision "$revision" --model claude-opus-5-5 --json
prowl profiles update <profile-uuid> --base-revision "$revision" --model "" --json   # back to the runtime default
prowl profiles update <profile-uuid> --base-revision "$revision" --trust-project-folders true --json
```

`--base-revision` is the `revision` you read. When the Profile changed since (on the Mac, by
another caller, or Prowl restarted), the command fails with `PROFILE_CONFLICT` and stores
nothing: read the Profile again. `--trust-project-folders true` fails with `INVALID_ARGUMENT`
for a runtime whose `supports_project_trust` is false. The runtime cannot change; add a Profile for another
runtime. Icon, placement, Dedicated Home, Extra Arguments and environment variables are
edited in Settings on the Mac only.

Both writes refuse to store a Profile that runs unrestricted unless `--confirm-unrestricted`
is given: the error is `UNRESTRICTED_NEEDS_CONFIRMATION`, and `.error.details.cause` is
`execution_mode` or `extra_arguments`. This also applies to a duplicate of a Profile whose
Extra Arguments ask for the unrestricted mode, and to any later update of such a Profile.

### `prowl projects` and `prowl folders`

Find a folder on the Mac and add it as a project. A relative path starts at the current
directory.

```bash
prowl projects suggest --json            # Git repositories next to your projects, newest first
prowl folders list ~/Projects --json     # one level of subfolders; without a path, the home folder
prowl projects resolve ./app/Sources --json
root="$(prowl projects resolve ./app/Sources --json | jq -r '.data.root')"
prowl projects add ./app/Sources --expected-root "$root" --json
```

- `projects suggest` → `.data.suggestions[]` with `path`, `name`, `parent_path` and
  `modified_at`: repositories in the folders that hold your projects (one level), not yet
  added. At most 50.
- `folders list` → `.data.{path,home,parent_path,omitted_count}` and `.data.entries[]` with
  `name`, `path`, `is_repository`, `is_accessible`, `is_hidden`, `already_added` and
  `needs_mac`. Files are not listed.
- `projects resolve` changes nothing. `.data.root` is the folder of the project (the
  repository root for a folder inside a Git repository), with `name`, `kind` (`git` or
  `plain`) and `already_added`.
- `projects add` adds the project in the background: the selection, the focus and the front
  window do not change. It returns the `resolve` fields and `.data.worktree_id`, the worktree
  for `prowl create tab`. A repeat returns the project with `already_added: true`. With
  `--expected-root`, nothing is added when the folder now makes another root
  (`PROJECT_TARGET_CHANGED`).

macOS protects `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library` (with iCloud Drive)
and `/Volumes/*`: it can ask the person before Prowl reads them. These commands try such a
folder only when you name it. A listing does not open a protected subfolder (it shows only
its name and `needs_mac: true`), and `projects suggest` tries none. A try fails with
`FOLDER_NEEDS_MAC` when macOS denies the folder (`details.reason` is `denied`), or when the
read does not return within 10 seconds because macOS asks on the Mac (`no_answer`).

### `prowl worktree create`

This command is experimental. Its contract can change.

Create a worktree in a repository, in the background. Use it when nobody is at the Mac: the
selection, the focus and the front window do not change, and no alert or panel opens. The
sidebar shows the new row and its progress.

```bash
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch] [--json]

wt="$(prowl worktree create Prowl --branch fix/login --base origin/main --fetch --json)"
id="$(printf '%s\n' "$wt" | jq -r '.data.worktree.id')"
prowl create tab "$id" --profile Reviewer --background --json
```

- `<repository>` is a repository id, path or name, or the id, path or name of one of its
  worktrees; `.`, `..`, `./x` and `../x` start at the current directory. An id or a path
  wins over a name. A name that matches more than one repository fails with
  `TARGET_NOT_UNIQUE`; the message and `.error.details.candidates[]` give an id for each, so
  repeat the command with one. A remote folder is `alias:/path`. Unlike `create tab`, a
  local repository does not win over a remote one with the same name.
- `--branch` is the branch of the new worktree. Without it, Prowl makes a name
  (`.data.worktree.name`). An agent always passes `--branch`: the branch finds the worktree
  again when the command stops before it answers (see below).
- `--base` is the ref that the branch starts at. Without it, the base ref of the repository
  settings applies. Prowl checks the ref after the fetch and before git creates anything: a
  ref that names no commit fails with `BASE_REF_NOT_FOUND`, and no folder or branch exists.
  No branch or tag name starts with `-`, so a ref that starts with `-` (given as
  `--base=<ref>`) also fails with `BASE_REF_NOT_FOUND`; no git command gets it.
- `--fetch` fetches the remote of the base ref first (`origin` for `origin/main`, also
  spelled `remotes/origin/main` or `refs/remotes/origin/main`; a local ref has no remote).
  Without it, the setting **Fetch origin before worktree creation** decides. A failed fetch
  does not stop the creation: the result has a `fetch_failed` warning, and the base ref can
  be out of date.
- The copy rules, the location of the folder and the setup script are those of a worktree
  that is created in the app.

The result is `.data.worktree` (`id`, `name`, `path`, `root_path`, `kind`, and `host` for a
remote folder), `.data.base_ref` (absent when the branch started at `HEAD`), and
`.data.warnings[]` (`code` is `fetch_failed`, `message`; absent without a warning). In text
mode the warnings go to stderr.

While Git checks out the branch and Prowl copies files, the worktree stays pending.
A refresh cannot make it a target for `create tab` during this time.
The command succeeds after the app has loaded the new worktree and its first tab exists. So
`.data.worktree.id` is valid for `create tab` at once, and your tab cannot take the place of
the first tab, which runs the setup script. When the first tab does not open in 10 seconds,
the command fails with `WORKTREE_CREATE_FAILED` and `.error.details.created`.

One creation holds its branch name until it ends. A second `worktree create` for the same
branch, at the same time, fails with `BRANCH_ALREADY_EXISTS` and runs no git command.

Prowl first makes the branch with `git branch <name> <base>`, which fails when a branch
with the name exists (also one that another tool made after the checks of Prowl: then the
command fails with `BRANCH_ALREADY_EXISTS`). Then `wt` checks out that branch in the new
folder. When the creation fails after that, Prowl removes the worktree and the folder that
it made, and deletes the branch that it made when no worktree has it checked out and the
branch is still at its start commit (`git update-ref -d` with the start commit, so a branch
that gets a commit during the cleanup stays). Then it removes the upstream config of the
deleted branch. The command answers after this cleanup. A local destination that is a file
or a folder that is not empty fails before git runs.

When Prowl cannot prove that a branch is gone, it keeps the branch, and
`.error.details.kept_branch` names it: the branch got a commit after Prowl made it, a
worktree still has it checked out, a step of the cleanup failed, or the connection to a
remote host dropped while `git branch` ran. `git branch` can also fail after it wrote the
branch (for example when it cannot write the upstream config). When a branch with the name
exists after such a failure, the command fails with `BRANCH_ALREADY_EXISTS`, and
`.error.details` has `output_tail` (the git error) and `kept_branch`: the branch can be from
this attempt or from another tool, so Prowl does not delete it. Prowl never deletes a
branch that it did not make. To remove a kept
branch yourself, check that it has no work that you need, then delete it (for a remote
folder, run the commands on its host):

```bash
git -C <repository> log --oneline -3 <kept_branch>
git -C <repository> worktree list        # no worktree may have the branch checked out
git -C <repository> branch -D <kept_branch>
```

The creation has no time limit, because a copy of many files can take minutes. When you
stop the command (for example at the time limit of an agent tool), the creation continues
in the app. A worktree with the branch as its `name` is not proof that the first run made
it: it can be older, archived, or from another tool. So save the ids of
`prowl worktree list <repository> --include-archived --json` before the creation. After a
stop, list again and look at each worktree with the branch:

- None: run the same command again. `BRANCH_ALREADY_EXISTS` then means that the first run
  still holds the name, or that the branch exists without a worktree: wait and look again,
  and when there is still none, check the branch (`git branch --list <name>`).
- One that is new and not archived: a candidate from the first run. Confirm it (its `HEAD`
  is the base commit, and nothing else uses it) before you use its `id`. The first list can
  miss a worktree that Prowl did not load yet, so a new id alone is no proof.
- Anything else (an old one, an archived one, more than one): stop and check by hand.

A request does not join a creation that runs.

### `prowl mission`

Missions are experimental and off by default. Turn on **Settings → Advanced → Experiments →
Enable Missions** and restart Prowl. To turn them off, clear the same setting and restart.
This does not close existing Missions or release their worktrees. To check their status,
turn Missions back on and restart Prowl. If Prowl blocks an archive or deletion, you can
choose **Close Missions** in the app without turning Missions back on. This leaves the
worktree in place.

In the app, open the **Missions** page of the sidebar, choose **New Mission** and describe
the work. Prowl starts a *coordinator*: an agent that splits your text into Missions, chooses
where each one works, and reports at the end. You can start a coordinator before adding a
project. Use the folder button with a plus sign in the toolbar to add a repository for the
team. When you close the last coordinator tab while viewing it, Prowl returns to a
neighboring open project if there is one. With no projects, you return to **Open a
repository or folder**.

In **Options**, choose the coordinator’s Agent Profile and the repositories its Missions
can use. If the start fails, the row keeps your text for **Edit and Retry**. Prowl keeps
the failed pane open until its replacement is ready or the retry fails. If you switch
projects while the new coordinator starts, Prowl leaves you in the project you chose.

To start one team yourself, use a pane in its worktree and an Agent Profile for each seat. For example,
if you have a profile called `Developer`, run:

```bash
prowl mission start --adhoc --seat lead=Developer --seat dev=Developer --brief brief.txt
```

The lead starts now. The first task for `dev` starts its member. An agent must supply a brief.
You can omit it if you want to type directly into the lead's pane.

- The lead assigns work with `prowl mission assign dev --prompt task.txt` and sends the result
  to the parent with `prowl mission report --kind result --summary result.txt`.
- When you started the Mission, you decide about the result. Use the bell menu, or tell the lead in its
  pane that you accept it or what to change. The lead then runs `prowl task accept` or
  `prowl task return` with `--from-person`. Prowl allows this only after you typed in that pane since the
  lead sent the result, and `prowl mission log` shows that the decision came through the lead.
- You can answer a question of the lead in the bell menu or in its pane. The lead then runs
  `prowl mission reply <question-id> --text - --from-person`, and the item goes away. You give an approval only in the
  bell menu.
- The agent that New Mission starts asks you with `prowl mission report --kind question --text -` too. Its question is
  in the bell menu and in its row on the Missions page, and you can also answer it in its pane. Your Missions continue
  while the question is open.
- `prowl mission card` shows a member or a coordinator its instructions again. With `--coordinator`, it shows the
  instructions of a coordinator to each caller.
- `prowl mission status` lists open Missions and their members. Add a Mission ID to inspect
  a specific Mission, even after it closes.
- `prowl mission timeline` lists coordinator IDs, including failed starts and removed coordinators.
  Each entry shows the first nonempty line of the latest request, shortened for display.
  Run it in a shell you opened in Prowl. A coordinator in its own pane sees only its own history.
  Use `--coordinator <id>` to read the submitted requests, Mission briefs, questions, answers,
  launches, changes of parent, results, decisions and closures. A result and its decision can appear
  in different histories if the parent changed in between. When a record lacks evidence of ownership,
  the person's index reports the gap and neither history includes the body.
  The first brief appears under `mission.registered`. Later briefs assigned to the lead appear under
  `dispatch.bound`, even when the Mission kept running after a cancellation.
  The `dispatch.cancelled` entry shows which task ended and who cancelled it.
  `--agent <id>` opens the matching history or lists the matches if there
  are several. A missing file affects only its entry. The command leaves the inbox unchanged.
  Use `--limit <count>` (1–5000, default 100) and continue with `--after <sequence>` only when the
  command prints a continuation or the JSON has `next`.
- `prowl mission log <id>` shows its events in order. Use `--after <sequence>` to continue
  after the last event you read, or `--limit <count>` to change the page size.
- Both name the agents that they refer to. See [Identity of an agent](#identity-of-an-agent).
- `prowl mission close <id>` closes a Mission and its panes. The worktree and its branch stay. If
  the Mission has open work, the command lists that work and changes nothing. To close the
  Mission anyway, choose **Close Missions…** in the context menu of its worktree.
- Prowl closes a completed Mission after three days without work. The last day starts when its row on the
  Missions page can show the date. Click **Keep Open 3 Days** in the row to start the three days again. They also
  start again when you end a pause of the Mission or of all Missions. The close itself removes no files. If the
  worktree has work that is not on a remote branch, the Mission stays open and the row says why. While
  **Show Missions in the sidebar** is off, this close does not happen. The close after a merged pull request does not
  use that setting.
- `prowl mission reopen <id>` opens a closed Mission in the same worktree. The lead and the
  members that were running at the close resume their sessions. Cancelled tasks stay cancelled.
  Give the lead a new brief with `prowl mission assign lead --mission <id> --prompt brief.txt`.
  In the app, open **Recently Closed** at the end of the Missions page and click **Reopen**. The menu of a row there has
  **Show Log** and **Copy ID**.

### `prowl worktree archive`

This command is experimental. Its contract can change.

Archive a worktree, in the background. No alert and no toast show, and an alert that is
open stays. The selection changes only when the archived worktree is the selected one.

```bash
prowl worktree archive <worktree> [--force] [--json]

prowl worktree archive "$id" --json     # the id from `worktree create` or `list`
```

- `<worktree>` is a worktree id, path or name (the branch); `.` and `..` start at the
  current directory. An id or a path wins over a name. A name in more than one worktree
  fails with `TARGET_NOT_UNIQUE`; `.error.details.candidates[]` gives the ids. A remote
  folder is `alias:/path`. The command never takes the focused worktree or your own pane as
  a default.
- An open Mission prevents the archive. The error is `WORKTREE_BUSY` with `reason: mission`
  and the Mission IDs in `details.mission_ids`. `--force` cannot override it.
- The archive runs the archive script of the repository, as in the app, with no time limit.
  When the script fails, nothing is archived and the terminals stay
  (`ARCHIVE_SCRIPT_FAILED`, with the end of its output in `.error.details.output_tail`).
- An archive closes each terminal of the worktree, in each tab and each split. The app asks
  before it closes terminal work; the CLI cannot ask. So without `--force` the command
  archives nothing when a pane of the worktree has an agent that works or waits, a command
  that has reported progress for 10 seconds or more, or recent input: the error is
  `WORKTREE_PROTECTED`, and `.error.details.panes[]` names each pane (`id`, `tab_id`) with
  its `reasons`. This is the rule of the close confirmation, with two differences: an agent
  that is done does not stop the archive, also when nobody viewed its result in Prowl
  (`prowl read` and `prowl agents wait` do not mark a result as seen), and neither does an
  open question of a coordinator to the person. A
  [`prowl close`](#prowl-close) from an agent has the same differences. The archive closes
  that pane, and the result has an `unseen_result` warning that names the pane ids. Read
  the result before you archive.
- **A plain command is not protected.** A command that does not report progress to the
  terminal (a build or a test run without a progress report, a development server, a plain
  `sleep`) does not stop the archive, for how long it has run. The archive closes it, with
  no error and no warning. Before you archive, look at the worktree with `prowl list` and
  `prowl read`, and make sure that nothing there is still necessary.
- `--force` skips only that check, as `prowl close --force`. It closes the protected panes,
  also your own pane when you run inside the worktree; then you can lose the answer.
- The main worktree (`WORKTREE_IS_MAIN`), a plain folder or a workspace
  (`NOT_GIT_REPOSITORY`), and a worktree that another operation holds (`WORKTREE_BUSY`, with
  `.error.details.reason`: `archiving`, `creating` (a `worktree create` for it has not
  returned yet), `deleting`, `repository_removing`) are refused, also with `--force`.
- A worktree that is archived already is a success with an `already_archived` warning, so a
  repeat is safe. That success also waits until the list is saved and the terminals are
  closed. For a remote worktree the archive script does not run; the result has an
  `archive_script_skipped` warning when the repository has a script.

The result is `.data.worktree` (the values from before the archive) and `.data.warnings[]`
(`code`, `message`; absent without a warning). A success says that the worktree is archived,
the archived list is saved, and the terminals of the worktree are closed: `create tab` with
its id then fails with `TARGET_NOT_FOUND`. When you stop the command, the archive continues
in the app. Unarchive and delete a worktree in the app.

### `prowl worktree list`

This command is experimental. Its contract can change.

List the worktrees of the loaded Git repositories, also the worktrees that have no pane.
`prowl list` shows only worktrees with a pane. The command only reads: it changes nothing in
the app.

```bash
prowl worktree list [<repository>] [--include-archived] [--json]

prowl worktree list Prowl --json | jq -r '.data.items[] | select(.is_main | not) | .worktree.id'
```

- Without `<repository>`, the command lists each loaded Git repository, in the order of the
  sidebar. Plain folders and workspaces are not in the list.
- `<repository>` has the rules of `worktree create`: a repository id, path or name, or the
  id, path or name of one of its worktrees; `.` and `..` start at the current directory; a
  remote folder is `alias:/path`. A name in more than one repository fails with
  `TARGET_NOT_UNIQUE` (`.error.details.candidates[]` gives the ids); a plain folder or a
  workspace fails with `NOT_GIT_REPOSITORY`.
- In a repository, the order is that of the sidebar: the main worktree, the pinned
  worktrees, then the others. Archived worktrees are not in the list. With
  `--include-archived`, they come after the other worktrees of their repository, the oldest
  archive first.
- A worktree that a `worktree create` still makes (its pending row in the sidebar) is not in
  the list until the creation has made it and Prowl has loaded it.

Each item of `.data.items[]` has `worktree` (`id`, `name`, `path`, `root_path`, `kind`, and
`host` for a remote folder; the object of `prowl list`), `is_main`, and `archived`. An
archived item also has `archived_at` (ISO 8601). `.data.count` is the number of items. Give
`worktree.id` to `create tab` or `worktree archive`. The text output shows one line for each
worktree, `<project>:<name>  <path>`, with `main` or `archived <date>` at the end.

The list is what Prowl has loaded. After `git worktree add` (or another Git change) outside
Prowl, a local repository shows the change about 2 seconds later: wait about 3 seconds
before you list. A remote repository shows it after the next poll of its host, which can
take tens of seconds (10 seconds for the selected repository, 45 seconds for the others),
and no poll runs while the app is inactive. The command cannot start a refresh or wait for
one.

### `prowl skills`
Link the agent skills bundled inside the Prowl app (`Prowl.app/Contents/Resources/skills/`)
into agent skill folders as directory symlinks, so every runtime reads the skill version
that matches the installed app and updates propagate automatically. The whole group is
**local-only**: it never talks to the socket, never launches the app, and works with Prowl
closed.

```bash
prowl skills list [--json]                                   # every bundled skill × target with status
prowl skills install [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]...
prowl skills uninstall [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]...
prowl skills path <skill>                                    # bundled directory, for scripts and workflows
```

Targets are the verified skill directories; a target is *detected* when its parent
directory exists:

| `--target` | User scope | Project scope | Read by |
|---|---|---|---|
| `claude` | `~/.claude/skills` | `<repo>/.claude/skills` | Claude Code |
| `codex` | `~/.codex/skills` | `<repo>/.codex/skills` | Codex |
| `agents` | `~/.agents/skills` | `<repo>/.agents/skills` | Codex, Gemini CLI, Cursor Agent, OpenCode, Copilot CLI, Kimi CLI, Droid, Amp, Qoder CLI, Pi, Oh My Pi, Grok Build, Devin, Antigravity, TraeCode CLI |
| `devin` | `~/.config/devin/skills` | `<repo>/.devin/skills` | Devin |
| `antigravity` | `~/.gemini/antigravity-cli/skills` | `<repo>/.agents/skills` | Antigravity |
| `trae` | `~/.trae/skills` | `<repo>/.agents/skills` | TraeCode CLI |

- A bare `prowl skills install` links every user-installable bundled skill into every
  detected target; repeat `--target` to pick targets explicitly (an explicit target's
  directory is created even when it was not detected). Skills tagged `workflow` in `list`
  belong to workflow runs and refuse installation (`SKILL_NOT_INSTALLABLE`); `path` works
  for any bundled skill.
- Statuses: `installed` (link → this app), `not_installed`, `installed_different_source`
  (a link elsewhere, e.g. a Debug build, or a real directory), `broken` (dangling link —
  the app moved; `install` repairs it). For a foreign or dangling link, `list` also names
  where it points (`destination` in JSON, `→ path` in text), so you can tell which app owns
  the link before replacing it. Existing links are replaced; a real file or directory is
  never touched and fails the whole command with `INSTALL_CONFLICT` before anything
  changes. `uninstall` removes links only.
- `--scope project` acts on a repository: the Git root containing `--path <dir>` (or the
  current directory; worktrees included). Links never leave the repository — a target folder
  such as `.agents` that is a symlink to somewhere outside it fails with `INSTALL_CONFLICT`.
  The command prints one note: the links are absolute, Mac-specific paths and Prowl never
  edits Git state — use `.git/info/exclude` yourself if they should stay out of version
  control.
- User scope also covers the [Dedicated Homes](agent-profiles.md#dedicated-home-separate-account)
  of Claude Code and Codex profiles: `~/.prowl/agent-profiles/<id>/skills/<skill>`. A
  `claude` profile is selected with the `claude` target, a `codex` profile with the `codex`
  target; without `--target`, every such profile is included, also when no user target is
  detected. `--profile <id|name>` (repeatable, user scope only) changes only the named
  homes and leaves your home folder alone. Prowl never creates a profile home (launch the
  profile once first) and never follows an unexpected link. In a home, it replaces only a
  dangling link or a link into another copy of Prowl (for example a Debug build); any other
  link or a real folder is a conflict.
- Without `--profile`, a profile problem does not fail the command: the profile is reported
  as `skipped` or `conflict` with a reason and a hint (`!` lines and a `N profile(s) skipped`
  line in text), and the exit code is 0. A conflict in your home folder still fails the whole
  command before anything changes. With `--profile`, a conflict fails with
  `INSTALL_CONFLICT` and nothing changes.
- In a profile home, `uninstall` removes only links to Prowl apps and dangling links. A real
  file or folder, a link to somewhere else, or a copy that sync tracks stays: it is reported as
  `unchanged (…)` and does not stop the removal of the other links.
- When the profile's skills folder is synced (Settings › Sync › Dedicated Home Files), the
  link goes into the sync folder, and Prowl adds the line `/profiles/<id>/skills/<skill>` to
  `~/.prowl/config/.git/info/exclude`, so the link stays on this Mac. Sync keeps only a link
  into a real Prowl app (an absolute path outside `~/.prowl` into a `.app` whose bundle id
  is `com.onevcat.prowl` or `com.onevcat.prowl.*`) that Git really ignores. `uninstall` removes the
  link and that line. A skill folder that the sync repository already tracks is a conflict:
  it is a copy in the repository, and deleting it syncs the deletion to your other Macs. To
  move a local skills folder with links into sync, run `prowl skills uninstall --profile
  <id>` first, move it, then install again.
- Codex with a Dedicated Home still reads `~/.agents/skills` too, so a skill linked into both
  a Codex profile and the `agents` target shows twice in that profile, as it does for the
  `codex` and `agents` targets.

```bash
prowl skills list
prowl skills install                                 # all detected user targets and profile homes
prowl skills install --profile Work                  # only the Dedicated Home of the profile "Work"
prowl skills install prowl-cli --target codex        # one skill, one target (creates ~/.codex/skills)
prowl skills install --scope project --path ~/proj   # project-scoped links
skill_dir="$(prowl skills path prowl-cli)"
```

JSON is `prowl.cli.skills.v1` with `data.action` = `list` | `install` | `uninstall` |
`path`. `list` → `.data.skills[]` with `id`, `name`, `description`, `audience`, `path`,
`targets[]` (`id`, `detected`, `path`, `status`, optional `destination`), and `profiles[]`
(`id`, `name`, `runtime`, `path`, `status`, `synced`, optional `reason` and `destination`;
`status` adds `skipped` and `conflict`); `install`/`uninstall` →
`.data.scope`, `.data.root`, `.data.results[]` (`skill`, `target`, `path`, `before`,
`after`), for user scope `.data.profiles[]` (`id`, `name`, `runtime`, `path`, `synced`,
`status` = `ok` | `skipped` | `conflict`, `reason` and `message` when not `ok`, `results[]`; an
item that `uninstall` keeps has `reason` = `occupied` | `tracked` and optional `destination`),
and, for project scope, `.data.note`; `path` → `.data.skill.{id,name,audience,path}`.
Reasons: `home_missing`, `home_unsafe`, `skills_unsafe`, `sync_unavailable`, `tracked`,
`source_not_app` (a synced folder and a CLI that does not run from the app bundle, for
example with `PROWL_SKILLS_DIR`), `not_ignored` (a synced folder where Git would store the
link even with its exclude line, for example because of a `!` rule in a `.gitignore`),
`occupied`.
`PROWL_SKILLS_DIR` points the command at a different skills root for development.
Settings › Agents › CLI & Skills › **Agent Skills** offers the same user-scope actions
from the GUI (Install / Remove / Repair / Replace per skill × detected target) and shows
the same status as `prowl skills list` for your home folder; profile homes are CLI only — see
[settings](settings.md#agent-skills).

### `prowl sync`
Back up and sync `~/.prowl/config/` (Agent Profiles, Global custom commands, workflow
settings and workflows) through a Git remote. The command is **local-only**: it never
opens the socket and works with Prowl closed. A running Prowl follows the changed files.
The design is in `docs-ai/102-config-sync-command`; the user guide is
[sync-settings](sync-settings.md).

```bash
prowl sync setup git <remote-url> [--branch <name>] [--merge | --replace-local] [--allow-findings] [--dry-run]
prowl sync setup git --create <repo-name> [--merge | --replace-local] [--allow-findings] [--dry-run]
prowl sync status                                   # works offline for the local part
prowl sync [--allow-findings] [--dry-run]           # commit this Mac's changes, pull, push
prowl sync pull [--allow-findings] [--dry-run]      # commit, pull; never pushes
prowl sync push [--allow-findings] [--dry-run]      # commit, push; never merges
prowl sync abort [--dry-run]                        # undo a pull that stopped with a conflict
prowl sync disconnect [--dry-run]                   # forget the connection; config/ and .git stay
```

- **Setup connects; it never merges and never pushes.** It ends with `config/` as a Git
  repository on the branch, `origin` set, the local files committed, and
  `~/.prowl/sync.json` written. A first push or a first merge is the next `prowl sync`.
- **The branch** is `--branch`, else the default branch of the remote, else `main`.
- **Two different sets of settings** (this Mac and the remote have no common history) stop
  setup with `CHOICE_REQUIRED`. Run it again with `--merge` (the first sync merges them) or
  `--replace-local` (this Mac's `config/` goes to the Trash, and a clone of the remote
  takes its place). Do not pass either one without the user's consent.
- **`--create <name>`** uses the private GitHub repository `name` (or `owner/name`) when it
  exists and creates it with `gh repo create --private` when it does not. A public
  repository is refused.
- **`pull`, `push` and bare `prowl sync`** first commit this Mac's changes (`Sync from
  <computer name>`). `pull` merges the remote branch (a fast-forward when it can), and never
  pushes. `push` sends the commits only on top of the remote tip that it checked; when the
  remote has new commits it stops with `BEHIND_REMOTE` (run `prowl sync`). A remote branch
  that was deleted is not created again (`REMOTE_BRANCH_MISSING`).
- **Dedicated Homes.** Setup and successful pulls apply links for
  [shared instructions and skills](sync-settings.md#dedicated-home-files), even with
  Prowl closed. A `PROFILE_FILE_CONFLICT` warning means that an item needs attention
  on this Mac. The Git operation can still succeed.
- **A conflict is never resolved by the command.** The merge stops with `MERGE_CONFLICT`:
  the conflict markers stay in the files, and the output lists the files and gives a
  prompt for a coding agent. Resolve each file, stage it with `git add` (or `git rm` to
  accept a deletion), then run the continue command of the output: `prowl sync pull` after
  a pull, `prowl sync` after a sync. `prowl sync abort` undoes the pull instead. The command
  never stages during a merge: a file with conflict markers, or a resolution that is not
  staged, stops it again.
- **Findings.** Before each commit that it makes, and before each push, the command scans the
  added lines for GitHub, OpenAI, Anthropic, Slack and AWS tokens and for private keys. A
  finding stops the commit (`FINDINGS_BLOCK_COMMIT`, nothing is committed or staged) or the
  push (`FINDINGS_BLOCK_PUSH`, with safe advice to remove the value from the local commits).
  After you checked a value, `--allow-findings` lets that run commit or push it. A home path
  (`/Users/<name>/`) is a note, not a stop. Do not pass `--allow-findings` without the
  user's consent.
- **`--dry-run`** reports what the command would do and changes nothing. For a pull it also
  lists the conflicts that the merge would give.
- `config/` must be a folder, not a link, and not inside another Git repository (for
  example a dotfiles repository). A link inside `config/` (for example `workflows`), or a
  folder with its own repository, is a warning: Git does not store its files.
- The command never waits for input: Git and `gh` run without prompts, and an
  authentication failure is an error.

JSON is `prowl.cli.sync.v1` with `data.action` = `status` | `setup` | `pull` | `push` |
`sync` | `abort` | `disconnect`.

- `status` → `.data.state` (`not_set_up` | `not_connected` | `connected`), `.data.branch`,
  `.data.origin` (no credentials), `.data.git_operation`, `.data.unmerged_paths[]`,
  `.data.changed_paths[]`, `.data.pending` (`first_push` | `first_merge`), `.data.remote`
  (`state`, `branch_exists`, `ahead`, `behind`, `visibility`), `.data.pending_conflict`,
  `.data.last_run` and `.data.warnings[]`. When the remote cannot be reached, `status` still
  succeeds with `.data.remote.state` = `unreachable`.
- `setup` → `.data.row` (`clone` | `initialize` | `commit`), `.data.choice` (`none` | `merge`
  | `replace`), `.data.branch`, `.data.remote`, `.data.visibility`, `.data.steps[]`.
- `pull` / `push` / `sync` → `.data.committed_paths[]`, `.data.findings[]` (`stage`, `commit`, `path`, `line`, `kind`,
  `preview`; the value itself is never shown), `.data.pull` (`result`:
  `remote_empty` | `up_to_date` | `fast_forward` | `merged` | `merge_completed`;
  `incoming_commits`, `incoming_paths[]`, `predicted_conflicts[]`) and `.data.push`
  (`result`: `pushed` | `up_to_date` | `nothing_to_push`; `destination`, `branch`,
  `outgoing_commits`, `first_push`).
- `abort` → `.data.aborted`, `.data.discarded_paths[]`. `disconnect` → `.data.removed`.
- `MERGE_CONFLICT` is a failure (`ok: false`, exit status 1) with `.error.details.paths[]`
  (`path`, `kind`: `both_modified` | `both_added` | `deleted_by_us` | `deleted_by_them` |
  `added_by_us` | `added_by_them` | `markers_staged` | `other`),
  `.error.details.continue_command`, `.error.details.abort_command` and
  `.error.details.resolve_prompt`.

### `prowl workflow`
Discover, validate, and **run** Agent Workflow definitions — `.pwlworkflow` bundles
(`schema: prowl.workflow/v1`) that declare a multi-agent flow Prowl runs (roles, `message` /
`launch` steps with expected outputs, typed state, nested conditions/loops, and built-in/local actions). Definitions come from
three sources, later ones winning for the same id: the app bundle
(`Prowl.app/Contents/Resources/workflows/`, ids `prowl.*` are reserved for it) <
`~/.prowl/config/workflows/*.pwlworkflow` < `<repo>/.prowl/workflows/*.pwlworkflow`. `validate` and `schema` run
**locally** and work with Prowl closed; every other subcommand needs the app. The bundled
`prowl-workflow` skill (`skills/prowl-workflow/SKILL.md`, linked by `prowl skills install`)
teaches an agent to author, validate, run, and take part in workflows. The feature as a
whole — entry points, the start sheet, the run panel, Settings → Agents → Workflows — is in
[workflows](workflows.md).

```bash
prowl workflow list [target] [--json]                   # every definition visible to a worktree, with status
prowl workflow run <id|name> [source] [--role r=<binding>]... [--input k=v]... [--skip <step>]... [--json]
prowl workflow test-action <workflow> <action> [source] --input-json '<JSON object>' [--json]
prowl workflow status [run-id] [--json]                 # no args: the calling pane's run, role, awaited step
prowl workflow deliver [-|--file <path>] [--verdict <v>] [--token <t>] [--run <id> --step <id>] [--force] [--json]
prowl workflow cancel <run-id> [--json]
prowl workflow validate <bundle.pwlworkflow> [--scope bundle|user|repo] [--json]   # validate a bundle; exit 1 on errors
prowl workflow schema [--action] [--json]                          # workflow or action manifest JSON Schema (Draft 2020-12)
```

- `list` searches the repo source of one worktree: the caller's own pane's worktree, else the
  focused worktree, or any target (`pN`/`tN`/UUID/worktree id/name/path, or `--worktree`,
  `--tab`, `--pane`, `--target`). Without a resolvable worktree only the bundle and user
  sources are searched. Each `.data.workflows[]` item carries `id`, `name`, `description`,
  `scope` (`bundle` | `user` | `repo`), `path`, `enabled`, `valid`, `errors`, `warnings`, and
  `shadowed` (a higher-precedence source defines the same id, so this file is not the one
  that runs). A file that does not parse is listed with `valid: false` and no `id`. Invalid
  files never shadow valid ones.
- `run` starts the effective (unshadowed, valid, enabled) definition with that id or unique
  name. A workflow with a `current` role runs **from a pane**: the caller's own pane by
  default, or an explicit `pN` / pane UUID; outside a pane it fails with `SOURCE_REQUIRED`. A
  workflow without one runs in a worktree (the caller's, the focused one, or an explicit
  worktree target). Bindings are frozen before anything happens: `--role <launch role>=<profile
  name|UUID|auto>` (else the remembered profile for that role, then a profile matching the
  role's `suggest`, then the repository's Recommended profile — `PROFILE_NOT_FOUND` when nothing
  qualifies, `PROFILE_NOT_UNIQUE` for an ambiguous name; an override the role rejects is logged
  and falls through), `--role <pick role>=<pN|pane UUID>` (required; an agent pane of the same
  worktree that is not the source pane), `--input name=value` for declared inputs, `--skip
  <step>` for steps whose output nothing else needs. A pane belongs to at most one active run
  (`PANE_BUSY`). If the previous run ended but its step is still settling, wait and retry
  (`DISPATCH_PENDING`). An ordinary dispatch can stay open throughout the run. The
  response is the run (`.data.id`, `.data.status`, `.data.step`, frozen
  `.data.bindings`, `.data.run_directory`); when the run was started from the pane that is
  its `current` role and the first step messages that role, `.data.self_initiated` carries the
  line the runner would have typed (scoped read and completion commands included) and
  nothing is typed into the caller — read it and follow it yourself. The run directory is
  `~/.prowl/logs/workflow-runs/<root-name>-<root-hash>/YYYY-MM/<run-id>/`, including
  its frozen bundle and all runtime artifacts. The UUID remains searchable after the
  execution root is closed, moved, or deleted. See [history retention](workflows.md).
- `read [resource-id] --run <run-uuid> --invocation <number>` retrieves the assigned
  instruction (default) or a resource ID returned with it. An unknown ID returns the IDs
  available to the assigned caller. Prowl checks the caller pane,
  run, and invocation against the current task assignment. A resolved assigned pane needs
  no token. When caller resolution is unavailable, use the supplied `PROWL_WORKFLOW_TOKEN=`
  prefix (or `--token`) with the exact run and invocation. A token cannot override a
  resolved conflicting pane.
  Normal completion keeps the last task readable until reassignment, history cleanup,
  or app exit; cancellation, Skip, and activation revocation revoke access. `--json` returns `body`, `encoding`
  (`utf-8` or `base64`), `resources`, `invocation`, `offset`, `next_offset`, and `total_bytes`.
  Reads return at most 256 KiB. Continue with `--offset <next_offset>` until `next_offset` is absent;
  decode each chunk according to its encoding and concatenate its bytes. Resources
  include only assigned skills and explicitly passed workflow inputs/artifacts. A granted
  artifact directory returns a JSON list of its contained file IDs; read each ID separately.
  Reading content never delivers an output or completes a step.
- `deliver` delivers the output of the step this pane is working on: the body comes from piped
  stdin (`-`) or `--file`; `--verdict` supplies the declared verdict when the step requires
  one. Prowl attributes the delivery by the **caller pane** (its pending workflow activation) and
  checks the token the step handed out (`PROWL_WORKFLOW_TOKEN=… prowl workflow deliver -` for a
  typed step, the child environment of a launched role, or `--token`): a stale or wrong token
  is `TOKEN_INVALID`, a missing one `TOKEN_REQUIRED`, a pane whose step moved on
  `STEP_NOT_EXPECTING`. `--run <id> --step <step>` is the manual path from outside the role's
  pane (no token needed); when the calling pane is itself waiting for a different step, the
  explicit target needs `--force` (`ROLE_MISMATCH` otherwise). The command answers only after
  the output is in the run directory: `.data.delivery.state` is `delivered` (the run advanced)
  or `provisional` — the body had issues a non-strict step tolerates (missing sections, an
  undeclared verdict, …), listed in `.data.delivery.warnings[]`; it is on disk but the run waits
  for a decision in Prowl (accept, ask again, skip). Empty bodies are `OUTPUT_INVALID`, bodies
  above the step's cap `OUTPUT_TOO_LARGE`, and `strict: true` steps reject issues outright.
  `task done` and `task fail` apply only to the named task. If only the
  workflow step is pending, `agents dispatch-complete` returns `WORKFLOW_DELIVERY_REQUIRED` with the delivery command.
- `status` without an argument answers "who am I": the calling pane's active run, its role,
  the step in progress, and — for the role that owes it — the awaited output with its
  requirements and completion commands (`.data.activation`). With a run UUID it reports that
  run, live or, after an app restart, from saved history (`.data.source` is `live` or
  `record`; a record has no activation and no tokens). Runs an earlier app instance left
  unfinished are marked `interrupted` at launch; V1 does not resume them.
- While a run is active in the selected worktree, the toolbar's center status item shows its
  current step (and the active-run count when several runs share the worktree). Hover previews the
  run panel; click keeps it open. The panel lists all active runs in that worktree, their role panes,
  repeat rounds and steps, the current instruction, run folder and log. A role chip focuses its
  exact pane. When a run needs attention, the panel exposes every recovery the runner currently
  permits: Focus Pane, Nudge Again, Keep Waiting, Retry, Relaunch Role, Accept as Delivered,
  Accept with a declared verdict, Ask Again, Skip Step, and Cancel Run as applicable. Skip shows
  whether the workflow continues or ends before confirmation. Successful completion uses the
  toolbar success toast; background attention/completion also enters Notifications and focuses the
  relevant pane when selected. When that worktree is already being viewed, the existing active-
  surface notification preference decides whether external delivery stays quiet.
- `cancel <run-id>` stops a live run, abandons the pending activation and reports the ended run.
  Ordinary runs keep their panes and output. A gate closes its own role panes on cancellation.
  Only the task giver or the person can cancel a gate. Attention states a run reaches (an agent that went idle without delivering, a blocked or vanished pane, a
  provisional delivery, a failed launch) are visible through `status` and the toolbar run panel.
- `validate` prints every diagnostic as `path:line:column: error[code]: message` (warnings
  likewise) and ends with `OK <id> (<name>)` or `INVALID …`. Errors make the command fail
  with `WORKFLOW_INVALID`; in JSON the full validate payload (`path`, `valid`, `workflow`,
  `diagnostics[]` with `severity`, `code`, `message`, optional `line`/`column`) is under
  `.error.details`, and a valid file returns it under `.data`. The scope decides whether a
  `prowl.*` id is allowed; it is inferred from the file's directory (`~/.prowl/config/workflows` or the old `~/.prowl/workflows` →
  user, any other `.prowl/workflows` → repo, elsewhere → user) unless `--scope` says
  otherwise. When the `prowl` binary is not inside an app bundle (a development build with
  `PROWL_SKILLS_DIR` unset), `skill:` references cannot be checked and are reported as
  `skill_unchecked` warnings instead of errors.
- `schema` prints the machine-readable definition schema for editors and authoring agents
  (`--json` wraps it as `.data.schema`). Structural rules live in the schema; cross-reference
  rules (undefined roles, premature `{{ deliveries.* }}`, loop verdicts, …) are enforced by
  `validate` only.

```bash
prowl workflow validate .prowl/workflows/review.pwlworkflow
prowl workflow list --json | jq '.data.workflows[] | select(.valid) | .id'
run="$(prowl workflow run review --role reviewer=Codex --input max_rounds=3 --json)"
printf '%s\n' "$run" | jq -r '.data.self_initiated.line'      # what to do now, when this pane is the current role
prowl workflow status --json | jq '.data.activation'           # what this pane owes, and how to deliver it
PROWL_WORKFLOW_TOKEN=… prowl workflow deliver - <<'EOF'
## Scope
…
EOF
prowl workflow cancel "$(printf '%s\n' "$run" | jq -r '.data.id')"
```

JSON is `prowl.cli.workflow.v1` with `data.action` = `list` | `run` | `status` | `deliver` |
`cancel` | `read` | `validate` | `schema`; `run`, `status`, and `cancel` share the run shape, `deliver`
nests it under `.data.run` beside `.data.delivery`. The activation names its expected
delivery with `activation.delivery`; the receipt stores the resulting record in
`delivery.record`.

`prowl workflow test-action <workflow> <action> [source] --input-json '<JSON object>' [--json]`
starts a real single-action run from a discovered bundle. Use `builtin:collect-worktree-context` or
`local:<id>`. Script bundles require prior native approval in Settings > Agents > Workflows;
`WORKFLOW_APPROVAL_REQUIRED` tells you to review the bundle. This command cannot grant approval.
It uses the same worktree, fixed bundle copy, process limits, cancellation, and action records
as a workflow run. Poll the returned run ID with `workflow status` and inspect its run directory.

`validate` accepts the bundle directory, not its `workflow.yaml`. Loose YAML files are not workflow bundles. See [Workflows](workflows.md#script-actions-and-bundles) for approval and results.

### Workflow fallback when caller identity is unavailable

An absent `.data.caller` does not prevent an explicitly targeted workflow. Select the
source independently, such as through the user's pane choice or a controller's recorded
`create tab` result, then pass its UUID:

```bash
prowl workflow run prowl.review-loop --pane <source-pane-uuid> --role reviewer="Pi Reviewer" --json
```

Do not infer the source from inherited `PROWL_PANE_ID`, the focused pane, cwd, or a
heuristic session match in `prowl agents`. If the source is not known, select it first;
the step token cannot identify an initiating pane before a run exists.

Check `.data.bindings` and `.data.self_initiated` in the response. If `self_initiated`
is present, follow its task immediately. Otherwise Prowl delivers the first message
when its target becomes idle. **If the selected source is your own pane, report the
run ID and end your turn.** Polling or waiting in that turn can prevent the first
task from arriving. An external observer can use `workflow status <run-id>`.

Use the exact token-prefixed `workflow read` and `workflow deliver` commands in each
assigned task. They work when the caller is unresolved; `Delivered` (JSON
`delivery.state == "delivered"`) confirms acceptance. Tokens do not authorize a
different task or override a known conflicting caller. Do not substitute manual
`--run --step --force` delivery for this protocol.

Later messages return to the fixed role-to-pane bindings, not to the focused pane.
This route preserves delivery to the selected source while it remains available;
it does not prove that source was the invoking agent or repair `.data.caller`.
Caller-scoped signals and ordinary dispatch completion still need resolved identity.

### Built-in Review Loop workflow

```bash
prowl workflow run prowl.review-loop --role reviewer="Pi Reviewer" --input min_rounds=2 --input max_rounds=4 --json
```

Start from the implementing agent and follow `data.self_initiated.line` to submit
the brief. The selected reviewer opens in a right split and stays for all rounds.
`focus` is optional. Minimum and maximum each accept 1–30; minimum must not exceed
maximum. Defaults are 2 and 4. The final summary distinguishes clean from a round
limit reached with remaining work; `completed` alone does not mean clean.
See [Built-in Review Loop](workflows.md#built-in-review-loop).

### Built-in handoff workflow

`prowl workflow run prowl.handoff --role receiver=Codex --json` asks the calling agent for
a briefing, saves a durable packet, and launches the selected Profile in a new tab with focus.
Use `--input next=save` to save only; no receiver binding or installed receiver Profile is
required. Launch roles proven unused by start inputs or skipped steps are not bound. Roles
in runtime-dependent branches remain required.

For self-initiated runs, follow `data.self_initiated.line` and its exact delivery command.
The workflow expression `actions.save.output.path` names the saved packet. For CLI inspection,
read `actions/save/<execution UUID>/result.json` under the reported `run_directory`; its
`path` field is the packet path.
Workflow completion confirms saving and optional launch, not completion of the receiver's
continued task. See [Built-in Handoff](workflows.md#built-in-handoff).

### `prowl read [target]`
Read a pane's content.

- `--last <n>` — last N lines (scrollback + screen); omit for a full snapshot.
- `--source <viewport|detection>` — `viewport` preserves the normal read behavior
  (default); `detection` reads the exact active-screen buffer used by agent-state
  detection, which can differ from the viewport when a pane is scrolled. If the
  running app is too old to honor `detection`, the CLI fails with `READ_FAILED`
  instead of returning viewport text; update or restart Prowl and retry.
- `--wait-stable` — re-read until the screen stops changing (best for live TUIs).
- `--stable-interval <50–5000ms>` (default 200), `--stable-period <100–60000ms>`
  (default 800), `--wait-timeout <1–300s>` (default 10) — tune the stable wait.

```bash
prowl read --pane "$pane" --last 200 --wait-stable --json
```
Response includes `mode` (snapshot|last), `source`
(screen|scrollback|mixed|detection), `truncated`, `line_count`, `text`, and (when
waiting) `stabilized`, `waited_ms`, `samples`. **`truncated: false` with fewer
lines than `--last` just means the pane has less history — don't retry.**
`truncated: true` flags a possibly-incomplete read.

For detector regression captures, omit `--last`, require the returned source, and
extract the JSON string without adding a newline:

```bash
# Run from the Prowl source checkout so the private staging path is ignored.
repo_root="$(git rev-parse --show-toplevel)"
test -f "$repo_root/Tuist.swift"
staging="$repo_root/.local/agent-screen-captures"
mkdir -p "$staging"
capture="$(prowl read --pane "$pane" --source detection --json)"
printf '%s\n' "$capture" | jq -e '.data.source == "detection"' >/dev/null
printf '%s\n' "$capture" | jq -j '.data.text' > "$staging/raw-capture.txt"
```

This is a diagnostic/capture source, not a more complete terminal-history read;
normal pane inspection should keep the default viewport source.

### `prowl send [target] [text]`
Type into a pane, optionally wait for completion and capture output.

- Text source: a positional text argument, or stdin. Without a positional text
  argument, `send` reads a pipe or a redirect to its end, so a slow writer works
  (`slow-command | prowl send --target p3`; a single positional argument is the
  text, not the target). A writer that keeps the pipe open without data makes it
  wait. An interactive terminal fails at once with `EMPTY_INPUT`. With a positional
  text argument, `send` does not wait for stdin; stdin that already has data is
  refused (`INVALID_ARGUMENT`).
- `--capture` — wait and capture the command's output (screen diff). **Requires
  OSC 133 shell integration** on the target; sends a trailing Enter; **cannot**
  combine with `--no-wait` or `--no-enter`.
- `--no-wait` — fire and forget.
- `--no-enter` — pre-fill text without submitting (submit later with `key enter`).
- `--timeout <1–300s>` — wait budget (default 30).

```bash
prowl send --pane "$pane" 'npm test' --capture --timeout 60 --json   # run & capture
prowl send --pane "$pane" 'long-task' --no-wait --json               # don't wait
printf '%s\n' 'echo a' 'echo b' | prowl send --pane "$pane" --capture # stdin
```
Response: `input` (source/characters/bytes/trailing_enter_sent), `wait`
(`exit_code`, `duration_ms`) when waiting, and `capture` (`text`, `line_count`,
`truncated`) when capturing. If the pane lacks shell integration you get
`CAPTURE_UNSUPPORTED` — drop `--capture` and use `read --wait-stable`, or redirect
the command's output to a file and `cat` it.

### `prowl key [target] [token]`
Send a keystroke.

- `--repeat <1–100>` — repeat the key.
- Tokens: named keys (`enter`/`return`, `esc`, `tab`, `backspace` — `delete` is an
  alias for backspace; use `delete-forward` for a forward delete — `space`, arrows
  `up`/`down`/`left`/`right`, `pageup`/`pagedown`, `home`/`end`,
  `f1`–`f12`, punctuation), single characters (`a`–`z`, `0`–`9`, etc.), and
  modifier combos joined with `-`: `cmd`/`command`, `shift`, `opt`/`option`/`alt`,
  `ctrl`/`control` — e.g. `ctrl-c`, `cmd-k`, `shift-tab`, `cmd-shift-p`.

```bash
prowl key --pane "$pane" enter --json
prowl key --pane "$pane" down --repeat 10 --json
```

### `prowl focus [target]`
Focus a worktree/tab/pane and bring Prowl to the front.

```bash
prowl focus --pane "$pane" --json
prowl focus --worktree MyApp --json
```

### `prowl canvas`
Switch to Canvas, lay out its cards, and read its state — for example, after creating
several agent tabs, tile them so all of them are visible at once:

```bash
for profile in Reviewer Tester; do prowl create tab "$wt" --profile "$profile" --json >/dev/null; done
prowl canvas layout tile --show
prowl canvas status --json | jq -r '.data.layout'
```

| Command | Effect |
| --- | --- |
| `prowl canvas show` / `hide` | Switch to Canvas / back to the normal view (no-op when already there). |
| `prowl canvas layout <arrange\|organize\|tile> [--show]` | Apply an automatic layout and keep it: Canvas re-applies it as cards are added or closed, until a card is moved by hand. The view refits. |
| `prowl canvas fit [--show]` | Zoom and pan so every card is visible; the layout mode is unchanged. |
| `prowl canvas status` | Report the state only. |

`layout` and `fit` act on the Canvas view: while Canvas is hidden they fail with
`CANVAS_NOT_SHOWING` unless `--show` switches to it first. Every action returns the state
after it ran — `.data.showing`, `.data.layout` (`arrange`, `organize`, `tile`, or `freeform`;
absent until Canvas has laid out cards), and `.data.card_count`. See
[canvas](canvas.md) for how the layouts behave.

### `prowl create tab`
Create a new terminal tab (deterministic — unlike `open`). Name the worktree that owns the
tab, either positionally or with `--worktree`; its path, `.` and `..` work too. Without a
worktree, the tab goes to the worktree of the pane that runs the command. Outside a Prowl
pane, a worktree is required.

`--path` sets the directory that the tab starts in. It can be any folder on this Mac, also
outside the worktree and outside all projects; a relative path starts at the current
directory. Without it, the tab starts in the directory of the worktree's focused pane.

```bash
prowl create tab --path . --profile Reviewer    # an agent in the current directory
prowl create tab --path /tmp/experiment         # a shell in a folder that is not a project
```

In the sidebar, the tab stays with its worktree. After Prowl restarts, a restored tab whose
directory is outside the worktree starts at the worktree root.

In a remote project, the tab runs `ssh` to the host and lands in the folder (or in `--path`,
a path on the host that must be inside the folder, checked by its text only). Its pane may show no output until Prowl has
prepared the connection.

```bash
pane="$(prowl create tab "$wt" --json | jq -r '.data.target.pane.id')"
```

Without `--background`, the new tab takes focus, so keystrokes a person is typing
at that moment land in the new shell. Use `--background` to preserve the current
selection and focus for both Shell and Agent Profile tabs. While Canvas is showing,
Prowl stays in Canvas: the new card is placed next to the focused card, takes focus,
and is scrolled into view.

Add `--profile <name|uuid>` to launch an enabled Agent Profile instead of a shell. An
optional kickoff prompt uses the sole stdin spelling `--prompt -`:

```bash
pane="$(
  prowl create tab "$wt" --profile Reviewer --prompt - --json <<'EOF' | jq -r '.data.target.pane.id'
Review the current diff and report actionable findings.
EOF
)"
```

`--prompt -` requires a pipe or heredoc; it rejects interactive stdin instead of waiting
for `Ctrl-D`. Prowl carries the prompt outside the terminal's initial PTY input and expands
it as one quoted argument, so multiline, tab-containing, and long review instructions are
not interpreted by the shell line editor. The portable typed command runs unchanged in zsh,
bash, and fish; it removes the carrier from the Profile process environment, while the pane
shell retains the reserved carrier. NUL bytes remain invalid, and UTF-8 prompt input over
256 KiB is rejected before creating a surface. For larger requirement sets, keep the content
in a repository file and use the kickoff prompt to tell the Profile which file to read.

`--background` creates the tab without changing the selected worktree, tab, or
pane. Background split-pane creation still requires a Profile.

Claude Code, Codex, GitHub Copilot, Droid, Qoder, Pi, Oh My Pi, and OpenCode Profile launches
complete managed-signal preflight before a dispatch slot or surface is created. Safe preparation
failure launches the original argv unchanged.
JSON success then includes one optional `.data.warnings[]` item with
`code=managed_hook_degraded`; text mode keeps launch output on stdout and renders the warning
exactly once on stderr. No warning array is encoded when empty, and degradation never changes
receipt semantics.

### `prowl create pane`
Create a split beside an explicit pane anchor. The anchor is a pane UUID or current-process
`pN` handle, supplied positionally or with `--pane`; `--direction` is required. In a remote
folder, the split connects to the host on its own and starts where the anchor pane is on the
host (or in the folder when Prowl cannot tell).

```bash
pane="$(prowl create pane "$anchor" --direction right --json | jq -r '.data.target.pane.id')"
```

Directions are `right`, `left`, `up`, and `down`. Without `--profile`, the created pane
inherits the anchor's working directory and terminal configuration, becomes focused in that
tab, and is returned as `.data.target.pane.id`. Like `create tab`, the command selects the
anchor's worktree and tab. With `--profile`, it launches the selected Profile and may take a
kickoff prompt from `--prompt -`; `--background` inserts the split without focusing it or
selecting a hidden anchor's worktree/tab.

`.data.anchor` (`.data.anchor.pane.id`) records the source pane as resolved before the split
(its `focused` flag is pre-split state), `.data.direction` records the public direction, and a
Profile launch adds
`.data.launch.{profile_id,profile_name,agent}`. The CLI requires this metadata for
`--profile`, so an older app cannot silently return an ordinary shell. A mismatch error warns
that the older app may already have created a resource; inspect `prowl list` and close it
before retrying. The operation targets the anchor directly; it never depends on current UI
focus.

### `prowl close`
Close one explicit tab or pane. The positional form uses a UUID, `pN`, or `tN`; the
long forms are `--pane <uuid|pN|N>` and `--tab <uuid|tN|N>`. `close` rejects
worktree targeting and has no focus fallback. Protected agent work, a long-running
command, or recent input (the last 10 seconds, or text that an input method still
composes) stops a close without `--force`; use that flag only after positive
identification. What happens depends on who runs the command:

- **You, in a shell** (or a caller that Prowl cannot identify): Prowl asks on the Mac, and
  the command waits until someone answers. It also asks when the coordinator in the pane has
  a question for you with no answer. Other CLI requests and Remote Mirror keep working
  meanwhile. It returns `CLOSE_FAILED` when the prompt is cancelled, when another close
  prompt is already open, or when the target went away, or a tab's panes changed, before
  the answer. The message says which.
- **An agent:** Prowl does not ask. The command fails at once with `CLOSE_PROTECTED`, and
  nothing closes. An agent that is done does not stop the close, also when nobody viewed its
  result in Prowl: the pane closes, and the result has an `unseen_result` warning. Read the
  result before you close the pane. While a workflow run waits for a delivery from that
  agent, the close fails too, also when you read its result: wait for the delivery
  (`prowl workflow status <run>`), or cancel the run.

The close is undoable in the GUI for Ghostty's `undo-timeout`
(5 s by default): the pane's process keeps running until then, but the CLI treats
the close as final — the old handle is dead, and a restored pane appears with a
new handle.

```bash
prowl close "$pane" --json
prowl close --tab "$tab" --json
```

> `prowl tab create`, `prowl tab close`, and `prowl pane close` are deprecated
> compatibility aliases. They warn on stderr and will be removed after one release.

### `prowl open [path]` (the default command)
Navigate Prowl to a path (or bring it to front with no argument). It may focus an
existing pane or create a tab — it is **not** a deterministic "new pane" command.
For a guaranteed fresh shell, use `create tab`.

```bash
prowl open ~/projects/app     # open/focus that project
prowl open                    # just bring Prowl forward
```
Supports `~` and `file://`. Reports `resolution` (no-argument / exact-root /
inside-root / new-root), `app_launched`, `brought_to_front`, `created_tab`, and a
`target`.

### `prowl handoff` (retired)

For one release, `prowl handoff …` accepts legacy arguments only to return `HANDOFF_RETIRED`.
It never contacts Prowl or writes artifacts. Use one of these replacements instead:

```bash
prowl workflow run prowl.handoff --role receiver=<Profile>
prowl workflow run prowl.handoff --input next=save
```

Follow the returned self-initiated delivery instruction to submit the briefing.

## Transport & app launch

- Socket: `~/Library/Application Support/com.onevcat.prowl/cli.sock` (override with
  `PROWL_CLI_SOCKET`). If that primary path would exceed the AF_UNIX 104-byte
  limit (e.g. a very long home-directory path), it falls back to
  `$TMPDIR/prowl-cli.sock`.
- If the app isn't running, the CLI launches it (`open -a Prowl`) and waits up to
  ~15s for the socket — except when `PROWL_CLI_SOCKET` is set.
- Prowl can answer before it has restored the terminal layout of the last session. The
  restore replaces the panes that are open in its worktrees, so commands that open a pane
  wait for it:
  - `create`, `tab create`, and `workflow run` wait up to 30s. After that time they fail
    with `TIMEOUT` and open nothing; retry.
  - `agents resume` waits within its own `--timeout`, and fails in the same way.
  - `open` waits up to 10s and then continues, so the restore can still close its tab.

  `list` answers immediately, and can lack the panes that are not restored yet.
- A separately launched (Debug) app needs both its own `PROWL_CLI_SOCKET` and the CLI
  built with it (`./.build/debug/prowl` from that checkout, or
  `Prowl Debug.app/Contents/Resources/prowl-cli/prowl`); the installed `prowl` may
  report the same version yet lack newer commands.
- Sandboxed agents must be allowed to connect to the Unix socket. If the CLI
  reports `SOCKET_PERMISSION_DENIED`, allowlist the socket path in the agent
  sandbox, run `prowl` outside that sandbox, or start both the app and CLI with
  the same `PROWL_CLI_SOCKET` pointing at a sandbox-accessible path.
- Framed protocol: 4-byte length prefix + JSON, both directions.

## Error codes

| Code | Meaning / recovery |
|------|--------------------|
| `APP_NOT_RUNNING` | Prowl is not reachable, or the socket is missing/stale. Start or restart Prowl, then retry. |
| `SOCKET_PERMISSION_DENIED` | The socket exists but the client cannot connect, usually because a sandbox blocked the Unix socket. Allowlist the socket path, run outside the sandbox, or use matching `PROWL_CLI_SOCKET` values for both app and CLI. |
| `MISSION_BOUNDARY` | The caller or the target is a member of a Mission, and the command does not cross that boundary. Nothing was sent or changed. The message names the command to use instead; do not look for another path. |
| `TARGET_NOT_FOUND` | Selector matched nothing — re-run `list` and pick a UUID or current short handle. |
| `TARGET_NOT_UNIQUE` | Selector matched several — be more specific (use `--pane`). |
| `PROFILE_NOT_FOUND` | No enabled Profile matches the UUID or exact name — re-run `profiles list`; disabled Profiles cannot launch. |
| `PROFILE_NOT_UNIQUE` | Several enabled Profiles have the exact name — use the Profile UUID from `profiles list`. |
| `PROFILE_CONFLICT` | `profiles update`, or `profiles add --duplicate-of`: the Profile changed after you read its `revision` (or Prowl restarted). Nothing is stored; read the Profile again. |
| `UNRESTRICTED_NEEDS_CONFIRMATION` | `profiles add` or `profiles update` would store a Profile that runs unrestricted. Nothing is stored; `details.cause` is `execution_mode` or `extra_arguments`. Repeat with `--confirm-unrestricted`. |
| `FOLDER_NEEDS_MAC` | `projects resolve`, `projects add` or `folders list`: the path is in a location that macOS protects, and Prowl could not read it. `details.path` is the protected path; `details.reason` is `denied` (allow Prowl in System Settings > Privacy & Security > Files and Folders), `no_answer` (macOS asks on the Mac: answer there, then try again) or `not_tried` (a repository root or Git folder that the command did not name: add the folder in Prowl on the Mac). |
| `PROJECT_TARGET_CHANGED` | `projects add --expected-root`: the folder now makes another project root (`details.root`). Nothing is added; run `projects resolve` again. |
| `TARGET_NOT_FOUND` / `TARGET_NOT_UNIQUE` (`worktree create`, `worktree archive`, `worktree list`) | No loaded repository or worktree matches the reference, or it matches more than one repository (`create`, `list`) or more than one worktree (`archive`). For the second, `.error.details.candidates[]` has `id`, `name` and `path`: repeat the command with one `id`. |
| `NOT_GIT_REPOSITORY` | `worktree create`, `worktree archive`, `worktree list`: the target is a plain folder or a workspace, which has no worktrees. |
| `BRANCH_NAME_INVALID` / `BRANCH_ALREADY_EXISTS` | `worktree create --branch`: the name has a space or is not a valid Git branch name; or the repository already has a branch or a worktree with the name, or another creation that runs now holds it. Nothing was created; choose another name. With `.error.details.kept_branch`, `git branch` failed (the git error is in `.error.details.output_tail`) and the branch exists now: it can be from this attempt, so check it before you use or delete it (see `worktree create`). |
| `BASE_REF_NOT_FOUND` | `worktree create`: the base ref names no commit (after the fetch) or starts with `-`; without a base ref, `HEAD` names none (a repository without a commit). Nothing was created; pass an existing ref with `--base`, or `--fetch` for a ref that only the remote has. |
| `WORKTREE_IS_MAIN` | `worktree archive`: the target is the main worktree. It cannot be archived, also with `--force`. |
| `WORKTREE_BUSY` | `worktree archive`: another operation holds the worktree. `.error.details.reason` is `archiving` (an archive runs: wait, then check with `list`), `creating` (a `worktree create` for it has not returned yet), `deleting`, or `repository_removing`. |
| `WORKTREE_PROTECTED` | `worktree archive` without `--force`: the archive would close terminal work. `.error.details.panes[]` has `id`, `tab_id` and `reasons` (`agent_active`: an agent works or waits; `long_running_command`; `recent_input`). Nothing changed. Let the work end, or ask the user before you repeat with `--force`. |
| `CLOSE_PROTECTED` | `close` from an agent without `--force`: the pane, or a pane of the tab, has terminal work. `.error.details.panes[]` has `id`, `tab_id` and `reasons`, as for `WORKTREE_PROTECTED`; `.error.details.workflow_steps[]` has `run_id`, `step`, `role` and `pane_id` when a workflow run waits for a delivery from an agent there. Nothing changed. Let the work end, or ask the user before you repeat with `--force`. |
| `ARCHIVE_SCRIPT_FAILED` | `worktree archive`: the archive script of the repository failed. The worktree is not archived and its terminals stay. `.error.details.output_tail` has the last lines of the script, `.error.details.exit_code` its exit code. |
| `WORKTREE_ARCHIVE_FAILED` | `worktree archive` failed for another reason. With `.error.details.archived`, Prowl archived the worktree, but did not save the list or close the terminals in 10 seconds: do not archive it again. Without details: the project list did not load, or the worktree was removed while its archive ran. |
| `WORKTREE_LIST_FAILED` | `worktree list`: the project list did not load in 30 seconds after the launch of Prowl, or the command was cancelled. Try again. |
| `WORKTREE_CREATE_FAILED` | `worktree create` failed for another reason. With `.error.details.output_tail`, git or the copy of files failed: the array has the last lines of the output (it can be empty), and Prowl removed what the attempt made. `.error.details.kept_branch`, when it is there, names a branch that can remain: check it and delete it yourself (see `worktree create`). With `.error.details.created`, git made the worktree at `details.path`, but Prowl did not load it in 30 seconds, or its first tab did not open in 10 seconds (the message says which): do not create it again. Use `details.id` when it is there; else find the worktree in the sidebar, or name it by `details.path` (`label:path` with `details.host.label` for a remote folder). Without details: the project list did not load, the repository is being removed, or no default name is free. |
| `AGENT_NOT_FOUND` / `AGENT_UNSUPPORTED` | `agents read` target no longer hosts an agent, or it is not Codex/Claude Code/TraeCode CLI; `agents wait <pane> --until …` saw no detected agent within its ten-second appearance grace; `agents dispatch` or `message` targeted a pane with no detected agent. Re-run `agents`. |
| `AGENT_RESUME_UNSUPPORTED` / `AGENT_RESUME_REFUSED` / `AGENT_RESUME_FAILED` | `agents resume`: the runtime of the record has no resume form; the resume was refused before it opened a pane (`.error.details.reason`); or the new pane did not host the agent of the record (`.error.details.cause`, `.error.details.pane`). The record stays gone, except with the cause `dispatches-not-moved`; see `agents resume`. |
| `DISPATCH_NOT_FOUND` | The ID does not identify a record of the requested kind, or `dispatch-complete` found no open task. |
| `DISPATCH_INTERRUPTED` | Prowl restarted with this dispatch pending (`.error.details.cause` is `app.restart`), or the pane of its agent closed (`app.pane-closed`) or that agent exited (`app.agent-gone`). With `.error.details.agent_id`, `prowl agents resume <agent_id>` makes it pending again in a new pane (ask the person first after a closed pane); a resumed task gets a new pointer automatically. Otherwise inspect the work and abandon the old dispatch if it is no longer needed. |
| `DISPATCH_CONTEXT_REQUIRED` | Run the task command or `dispatch-complete` from the assigned Prowl pane. |
| `TASK_ID_REQUIRED` | For `agents dispatch-complete`, find the task you worked on in `.error.details.tasks` and use `task done` or `task fail` with its assignment. For `agents dispatch` or a prompted `create`, pass `--serves <id>` to name the parent task. These commands omit the list. |
| `TASK_STALE_ASSIGNMENT` | Read the current assignment again before acting. The old answer changed nothing. |
| `TASK_STALE_SUBMISSION` | `task accept`, `return`, `cancel` or `move`: the submission is not the current one. Read the task again and review the current answer. |
| `TASK_INVALID_DECISION` | The task was already decided, its answer is a failure that cannot be accepted, or its state does not allow the decision. |
| `TASK_RETURN_LIMIT` | The task has already been returned twice. Accept or cancel it. |
| `TASK_HOLDER_GONE` | The holder is gone. Use `task move` or `task cancel`. |
| `DISPATCH_TARGET_BUSY` | Another input delivery is in flight, or interactive input is protected. Check the pane before retrying. |
| `DISPATCH_ALREADY_COMPLETED` | The answer differs from the stored receipt. Check the result by ID. |
| `DISPATCH_SOURCE_MISMATCH` | The caller does not hold the task (for `task done` and `task fail`, `.error.details.tasks` lists the open tasks that it does hold), or `dispatch-abandon` targeted a pending workflow step. Use `workflow cancel <run-id>` to stop the run. Interrupted steps can still be abandoned by ID. |
| `DISPATCH_ALREADY_TERMINAL` | The record completed, is gone or was abandoned with a different reason. Repeating the original abandonment returns the same receipt. |
| `DISPATCH_FAILED` | For `agents wait --dispatch`, only a completed record with `outcome=failed` confirms worker failure. If the record is pending or absent, restore storage access and wait on the same ID without dispatching again. |
| `DISPATCH_ABANDONED` / `DISPATCH_NEEDS_INPUT` / `DISPATCH_INCOMPLETE` | `agents wait --dispatch` structured outcomes; `.error.details` retains the record, target, and evidence (see **Dispatch completion and waiting**). |
| `MESSAGE_QUEUE_FULL` / `MESSAGE_FAILED` | `message`: 50 lines already wait for the pane, or Prowl could not hold the line or confirm its Enter. For `MESSAGE_FAILED`, check the pane before sending again. |
| `SOURCE_REQUIRED` | A caller-owned command such as `agents signal`, `workflow run` of a workflow with a `current` role, `workflow status` without a run id, or `workflow deliver` without `--run --step` could not map the socket peer ancestry to a Prowl pane. Run it inside the source pane without tmux/detached wrappers, or use an explicit selector where that command permits one. |
| `AGENT_GONE` | The meaning is mode-specific: a signal caller disappeared, a dispatch worker became terminal, or a generic condition target closed. Inspect `.error.details.mode`; dispatch details retain a record, while condition details retain the requested condition and exact surface observation. |
| `BLOCKER_UNREADABLE` | A blocked screen was detected but Prowl could not safely extract its current interaction text. Re-run `agents read` or inspect with `read`. |
| `SESSION_UNRESOLVED` / `RESULT_NOT_FOUND` / `RESULT_INCOMPLETE` / `RESULT_TOO_LARGE` | `agents read --result-only` could not provide one trustworthy complete result. Drop `--result-only` to retain the live snapshot and inspect `.data.result`. |
| `SKILL_NOT_FOUND` / `TARGET_NOT_FOUND` (`skills`) | No bundled skill, supported target, or profile (`--profile`) with that id or name — re-run `prowl skills list` or `prowl profiles list`. A bare `skills install` also reports `TARGET_NOT_FOUND` when no target directory is detected and no profile has a Dedicated Home; pass `--target`. A `--profile` name that more than one profile has is `TARGET_NOT_UNIQUE` with `.error.details.candidates[]` (`id`, `name`, `runtime`); use the id. |
| `CHOICE_REQUIRED` (`sync`) | This Mac and the remote have different settings. Ask the user, then run `sync setup` again with `--merge` or `--replace-local`. |
| `CONFIG_NOT_DEDICATED` / `CONFIG_IN_OTHER_REPOSITORY` (`sync`) | `~/.prowl/config` is a link, has a `.git` file instead of a folder, or is inside another repository. Sync it with that repository by hand. |
| `ORIGIN_MISMATCH` / `PUSH_URL_UNSUPPORTED` (`sync`) | `config/` already has a different `origin`, or Git pushes to a URL that is not its fetch URL (a push URL, or a `url.*.pushInsteadOf` rule). To move the backup to a different repository, run `sync disconnect`, change `origin` with `git remote set-url`, then `sync setup` again. |
| `MERGE_IN_PROGRESS` / `GIT_OPERATION_IN_PROGRESS` (`sync`) | `config/` has an unfinished merge or another Git operation. Finish or abort it first. |
| `REMOTE_UNREACHABLE` / `REMOTE_PUBLIC` / `BRANCH_NOT_FOUND` / `BRANCH_REQUIRED` (`sync`) | The remote cannot be reached (network, authentication), is public, does not have `--branch`, or has no default branch: pass `--branch`. |
| `GIT_IDENTITY_MISSING` / `GIT_NOT_FOUND` / `GH_NOT_FOUND` (`sync`) | Set `user.name` and `user.email` with `git config --global`, install the Command Line Tools, or install `gh` (only for `--create`). |
| `MERGE_CONFLICT` (`sync`) | A pull stopped with conflicts. Show `.error.details.paths` and `.error.details.resolve_prompt` to the user, or resolve the files when asked; stage them, then run `.error.details.continue_command` (never a command that pushes after a pull). `prowl sync abort` undoes the pull. |
| `RESOLUTION_NOT_STAGED` (`sync`) | A merge is in progress, and a resolved file is not staged. Stage it with `git add` (or `git rm`), then run the continue command again. |
| `BEHIND_REMOTE` / `PUSH_REJECTED` (`sync`) | `push`: the remote has commits that this Mac does not have, or it changed during the push. Run `prowl sync` to pull them first. |
| `REMOTE_BRANCH_MISSING` (`sync`) | The remote branch was deleted. Prowl does not create it again; run `sync setup git` again to start a new backup there. |
| `SKILL_LINK_NOT_IGNORED` (`sync`) | A bundled skill link of `prowl skills install` in a synced skills folder has its `.git/info/exclude` line, but Git would still store it (a `!` rule in a `.gitignore`, or the link is tracked). Nothing is committed or pushed. Fix the ignore rule, or run the `prowl skills uninstall --profile <id>` that the message names, then sync again. |
| `IGNORED_FILE_IN_THE_WAY` (`sync`) | The remote has a file at the place of a file that Git ignores on this Mac (for example through `.git/info/exclude`). The pull stops before it changes a file. Move the local file away, or stop ignoring it, then pull again. |
| `FINDINGS_BLOCK_COMMIT` / `FINDINGS_BLOCK_PUSH` (`sync`) | A value that looks like a token or a private key is in the changes or in an outgoing commit. `.error.details.findings[]` names the file and line, and `.error.details.advice` says how to remove it. Ask the user; repeat with `--allow-findings` only when the user confirms that it is not a secret. |
| `SYNC_NOT_CONNECTED` (`sync`) | This Mac has no sync connection (no `sync.json`, or `config/` is not a repository). Run `sync setup git`. |
| `SETTINGS_NOT_MIGRATED` (`sync`) | This Mac has the settings file of an earlier Prowl (`~/.prowl/global.user.json`), and the app did not move it to `~/.prowl/config/` yet. Ask the user to open Prowl once, then run the command again. |
| `SYNC_BUSY` (`sync`) | Another sync operation (CLI or Settings) holds `~/.prowl/sync.lock`. Try again when it ends. |
| `SKILL_NOT_INSTALLABLE` | The skill is a workflow skill; it is materialized by workflow runs, not installed. Use `prowl skills path`. |
| `INSTALL_CONFLICT` | A real file or directory occupies a skill link slot, or a project-scope target folder is a symlink leading outside the repository; nothing was changed. Remove or fix it manually, or choose other targets. With `skills --profile`, a named profile home has a conflict (see the `reason` of `prowl skills list`). |
| `BUNDLE_NOT_FOUND` | The `prowl` binary is not inside a Prowl app bundle and `PROWL_SKILLS_DIR` is unset or invalid — run the installed `prowl` or set the override. |
| `INVALID_SKILL_FRONTMATTER` | A bundled (or `PROWL_SKILLS_DIR`) skill's `SKILL.md` frontmatter is malformed — fix the override skill, or reinstall Prowl if the bundle itself is damaged. |
| `WORKFLOW_INVALID` | `workflow validate` found errors, or `workflow run` named a definition with errors; the full diagnostics are in `.error.details` (JSON) or on stdout (text). Fix the file and re-run. |
| `WORKFLOW_NOT_FOUND` / `WORKFLOW_DISABLED` | No workflow definition with that id or unique name is visible to the worktree, or it is switched off — re-run `workflow list`. |
| `RUN_NOT_FOUND` | No live run with that UUID (`cancel`, manual `deliver`), no record of it in any known worktree (`status`), or the calling pane is not part of an active run (`status` without arguments). |
| `PANE_BUSY` / `DISPATCH_PENDING` (`workflow run`) | The source pane or a `--role` pane already belongs to another active run, or is still settling a previous workflow step. An ordinary dispatch does not block a run. |
| `REMOTE_AGENT_UNSUPPORTED` (`agents dispatch`, `workflow run`) | The pane's agent runs on a remote host (a manual `ssh` session). It can be observed, but it cannot report a dispatch receipt or deliver workflow steps, because those run `prowl` inside the pane. |
| `PROFILE_NOT_FOUND` / `PROFILE_NOT_UNIQUE` (`workflow run`) | No enabled Profile satisfies a `launch` role (pass `--role <role>=<profile>`), or the given name matches several. |
| `STEP_NOT_EXPECTING` / `TOKEN_REQUIRED` / `TOKEN_INVALID` | `workflow deliver`: the calling pane holds no waiting activation (the step moved on, was skipped, or the run ended before the output was saved), the completion command was run without its token, or the token belongs to an earlier step. Re-run the latest completion command Prowl typed. |
| `ROLE_MISMATCH` | `workflow deliver --run --step` named a step other than the one the calling pane is waiting for; pass `--force` to deliver there anyway. |
| `OUTPUT_INVALID` / `OUTPUT_TOO_LARGE` / `VERDICT_REQUIRED` | `workflow deliver`: empty body (or, for a `strict` step, missing sections / bad format / bad verdict), body above the step's size cap, or a strict step that declares verdicts got none. Non-strict issues are accepted as `delivery.state = provisional` instead. |
| `WORKFLOW_DELIVERY_REQUIRED` | `agents dispatch-complete` ran in a pane that owes only a workflow delivery; the message carries the exact `prowl workflow deliver` command to run instead. |
| `REQUEST_CANCELLED` | The CLI disconnected before an in-app workflow request completed; the run itself was not affected. |
| `CANVAS_NOT_SHOWING` | `canvas layout` or `canvas fit` while Canvas is hidden; add `--show`. |
| `CANVAS_UNAVAILABLE` | Canvas cannot open because no worktree or folder is open; open one first. |
| `NO_ACTIVE_PANE` | No pane for focused-target; pass an explicit `--pane`. |
| `EMPTY_INPUT` | `send` got no positional text argument, and stdin is an interactive terminal or ended with no data. Text in an argument and in stdin together is `INVALID_ARGUMENT`. |
| `INVALID_ARGUMENT` | Bad flag/combo (e.g. `--capture --no-wait`) or out-of-range value. |
| `CAPTURE_UNSUPPORTED` | Target lacks OSC 133 — drop `--capture`, use `read --wait-stable`. |
| `WAIT_TIMEOUT` | `send` did not finish, or `agents wait` saw no matching evidence, before `--timeout`; wait details retain the last observation and signals. Raise `--timeout`, use `--no-wait` (send), or re-arm the wait. |
| `UNSUPPORTED_KEY` / `INVALID_REPEAT` | Check `prowl key --help`. |
| `PATH_NOT_FOUND` / `PATH_NOT_DIRECTORY` / `PATH_NOT_ALLOWED` | Fix the `open`/`create tab`/`projects`/`folders list` path, or the `skills --scope project` start point (`--path` and the current directory must lie inside a Git repository). |
| `LAUNCH_FAILED` | App launch or socket wait failed; the message includes the last socket diagnostic when available. |
| `TRANSPORT_FAILED` | Socket transport failed for a reason other than app availability or permission, such as `ENOTSOCK` or an invalid `PROWL_CLI_SOCKET` path. |
| `*_FAILED` (`LIST_FAILED`, `AGENTS_FAILED`, `PROFILES_FAILED`, `PROJECTS_FAILED`, `WORKTREE_CREATE_FAILED`, `WORKTREE_ARCHIVE_FAILED`, `WORKTREE_LIST_FAILED`, `SKILLS_FAILED`, `FOCUS_FAILED`, `SEND_FAILED`, `READ_FAILED`, `CREATE_FAILED`, `CLOSE_FAILED`, `TAB_FAILED`, `PANE_FAILED`, `OPEN_FAILED`, `WORKFLOW_FAILED`, `CANVAS_FAILED`) | The action itself failed. |

## Safety & self-targeting

- If your shell runs **inside a Prowl pane**, `$PROWL_PANE_ID` is *you* — except inside
  Codex, where you are `.data.caller.pane.id` from `prowl list --json` (see
  [Identity](#identity-which-pane-am-i)). Compare every target against it so you don't
  `key enter` into your own session; the focused pane is not a reliable stand-in (`open`
  and `focus` move it).
- Close commands require explicit targets and may prompt for GUI confirmation on
  protected work; `--force` bypasses the prompt.

## A complete loop (run, read, clean up)

```bash
# $self as resolved in "Identity: which pane am I?"
me="$(prowl list --json | jq -c --arg p "$self" '.data.items[] | select(.pane.id == $p)')"
pane="$(prowl create tab MyApp --json | jq -r '.data.target.pane.id')"
if [ -z "$me" ] || [ "$pane" = "$self" ]; then
  echo "refusing: self identity is unverified, or \$pane is me" >&2
else
  prowl send --pane "$pane" 'swift build' --capture --timeout 300 --json
  prowl read --pane "$pane" --last 100 --wait-stable --json
  prowl close "$pane" --json
fi
```

## Gotchas for agents (quick list)

- Resolve a UUID `pane.id` or current text `pN` before `read`/`send`/`key`/
  `focus`/close — never trust tab titles.
- You are `$PROWL_PANE_ID` (inside Codex: `prowl list --json` → `.data.caller.pane.id`),
  not "the focused pane"; look up your tab/worktree from it when you need them.
- Use `prowl agents --json` for discovery, then `prowl agents read <pN|uuid>` for
  a supported agent's status, blocker, and trustworthy result state; use `prowl list --json`
  when you need all panes, including ordinary shells.
- Use `prowl agents signal` only from the pane reporting the event; it never targets focus
  or another pane, and `turn-ended` never substitutes for a task receipt. Check
  `.data.signal.binding`: an `unbound` signal is diagnostics only.
- After launching an agent by hand (`send 'claude'`), wait until `prowl agents --json` lists
  the pane before arming waits or sending prompts: a wait tolerates ten seconds of detector
  latency, and text typed into a runtime that is still starting can merge with the next message.
- `--until idle|blocked` report the current state (a pre-existing signal needs the detector to
  agree); use `--until changed` to wait for the next turn edge.
- To give a running agent another task with a receipt, use `agents dispatch <pane> --prompt -`
  even while the agent is working. Keep the returned task ID.
- `agents read` returns `pending` while the agent works or is blocked, even if a previous turn
  completed.
- `--capture` needs shell integration; otherwise `read --wait-stable` or file
  redirection.
- `open` is navigation, not a guaranteed new pane — use `create tab` or `create pane`.
- For a new worktree, use `worktree create` and give `.data.worktree.id` to `create tab`. Do
  not run `git worktree add` yourself: Prowl then applies no copy rules and no setup script.
- To find each worktree of a repository, also one without a pane, use `worktree list`, not
  `list`. A change that Git made outside Prowl shows only after the next load (about 3
  seconds for a local repository; the next poll for a remote one).
- `worktree archive` closes each terminal of the worktree. Do not add `--force` by yourself:
  `WORKTREE_PROTECTED` means that an agent or a command still works there. Read
  `.error.details.panes`, wait or ask the user, and never archive the worktree that you run in.
  A success does not mean that the worktree was idle: a command that reports no progress is
  not protected. Look at the worktree with `list` and `read` before you archive it.
- In zsh, don't name a variable `status` (it's readonly).
- Pass shell values into `jq` with `--arg`.
