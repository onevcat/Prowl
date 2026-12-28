# `prowl mission` (experimental)

Turn on **Enable Missions** in Settings > Advanced and restart Prowl. Only Debug builds also accept
`PROWL_MISSIONS=1`. With the experiment off each command fails with `MISSIONS_DISABLED`. Existing
Missions still protect their worktrees. See [103.030](../../103-agent-teams/030-b13a-worktree-guard.md)
and [103.029](../../103-agent-teams/029-b1a-mission-core.md).

## `prowl mission status [<mission>]`

Without an ID it shows each Mission that is not closed, the oldest first. With an ID it shows that Mission in
any state. Any caller can read.

```json
{
  "missions": [
    {
      "id": "…", "name": "…", "state": "running", "created": "2026-12-28T00:00:00.000Z",
      "worktree": { "id": "/path/", "path": "/path/", "root": "/repo/", "branch": "fix-login" },
      "parent": { "kind": "agent", "agent_id": "…" },
      "seats": [{ "name": "lead", "profile_id": "…" }],
      "members": [
        { "name": "lead", "seat": "lead", "lead": true, "state": "live", "agent_id": "…", "pane_id": "…" }
      ]
    }
  ]
}
```

- `state` is `starting`, `running`, `interrupted`, `completed` or `closed`.
- `worktree.branch` is the branch at the start.
- `parent.kind` is `person` or `agent`. Only an agent has `agent_id`.
- A member is `starting`, `live` or `gone`. `agent_id` is absent before its first launch, and `pane_id` is
  absent when the member is not live.

## `prowl mission log <mission> [--after <sequence>] [--limit <count>]`

Shows the events of the Mission and of its members in order. An event never contains the text of a task or a
message.

```json
{
  "id": "…",
  "events": [
    { "sequence": 12, "time": "2026-12-28T00:00:00.000Z", "actor": "app", "kind": "member.started", "member": "lead" }
  ],
  "next": 12
}
```

`member` is absent for an event of the Mission, and for the `member.start_failed` of a new member, which the
failure removes. The sequence numbers are those of `prowl events export`, so they have gaps. `--limit` is from 1 to 5000 (default 1000). When `next` is present, pass it as `--after`.

## Errors

| Code | Cause |
| --- | --- |
| `MISSIONS_DISABLED` | The switch is off |
| `MISSION_NOT_FOUND` | No Mission has this ID |
| `INVALID_ARGUMENT` | The range of `log` is wrong |
| `MISSION_FAILED` | The store cannot be read, or this is a second instance of Prowl |
