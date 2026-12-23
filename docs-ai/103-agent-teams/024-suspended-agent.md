# A6a follow-up — Refuse a second launch while the previous process is suspended

A managed hook can confirm a resumed session after the detector has already published
the agent. The record book did not have a live record at publication time. Waiting for
a second publication could leave the new record without a process for its whole life.

When a hook confirms the session, retain the local launch PID and start time that matched
the hook caller's ancestry. A later empty detector sample cannot erase that evidence.
The normal detector path still records launch and engine processes. Only the same PID
with the same start time counts. These observations stay in memory.

Losing the agent from the pane still revokes its binding. The stored `gone` state and
event describe that loss. They do not establish that the process exited. Until it exits,
omit the row from `agents --gone` and refuse a second launch. A stopped process gets an
immediate `live` refusal. A process shutting down after a close still gets the existing
wait budget. If Prowl cannot verify a process, a foreground job in the last pane also
blocks the launch and hides the row. A shell at its prompt does not block recovery.
Neither does a CLI command that runs alone in the foreground and matches the
socket peer by PID and start time. A pipeline or an unrelated caller cannot claim this exception.

The refusal names the verified PID in text and in `error.details.pid`. No PID is guessed
from the foreground group. After the pane loses its binding, bringing the job back with
`fg` does not restore its agent ID or its authority. End the old process, then run
`prowl agents resume <agent-id>` to recover the saved identity in a new pane.

This guard prevents a second launch through Prowl. It does not reconcile jobs already
sharing a worktree, queue new work for a suspended job, or change the recovery transaction.
