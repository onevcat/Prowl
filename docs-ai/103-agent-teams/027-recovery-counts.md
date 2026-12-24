# A6a follow-up — Choosing an agent to resume

After a restart, a person can find the coordinator by its outstanding tasks. Show
both counts on each `prowl agents --gone` record, even when both are zero.

- **Given** counts undecided tasks the agent gave that are pending, interrupted,
  gone or completed with a requested notification. Use the same interrupted tasks
  as the [recovery digest](026-interrupted-tasks.md). Count each task once,
  regardless of how many times it has changed hands.
- **Held** counts interrupted tasks assigned to the agent. Workflow steps have no
  task giver. Exclude tasks with no recorded giver agent ID from both counts.

A [stopped process](024-suspended-agent.md) still owns its runtime session.
List it separately under `suspended` in `prowl agents` when the record is gone
and the stopped local PID and start time match. Include both counts and the PID.
This includes a stopped process in a [waiting resume](025-resume-startup-prompt.md)
even before Prowl has associated the session with the new pane. Only a match in
`.data.agents[]` confirms recovery. The old pane can already host a different agent.
Keep the live roster, its count, resume checks and authority unchanged. End the
stopped process before resuming the record. Bringing it to the foreground does
not restore the agent ID.

## Suspension during resume

If the process stops while the caller waits and Prowl can verify its PID and
start time, the call returns `AGENT_RESUME_FAILED` with `cause: "suspended"`,
the opened `pane` and the positive `pid` in `error.details`. Check for the
stopped process both when it leaves the foreground and when the call times
out before the detector reports that change. Once a call detects suspension,
end the wait for all callers. A late session report after `fg` cannot claim
the identity or its interrupted tasks. An ordinary timeout still allows
a late report. A new call while the process is stopped opens no pane and
returns `AGENT_RESUME_REFUSED` with `reason: "live"` and the same PID.

Prowl needs a process observation from the detector or a managed hook.
At a startup prompt before either observation, Ctrl-Z can leave a stopped
process out of the suspended list. The record can still appear in `--gone`
and another resume can start a second process for the session. Check the
waiting pane and its shell jobs before trying again. The person using that
pane should end the stopped process first.
