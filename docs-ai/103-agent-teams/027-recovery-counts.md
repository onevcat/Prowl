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
