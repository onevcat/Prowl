---
name: prowl-coordinator
description: >-
  Coordinate work as Prowl Missions: split one request into pieces, start a Mission with its own
  team and worktree for each, check the results, and report. Use this when the person asks this
  agent to split, delegate or coordinate work with Prowl ("split this into Missions", "start a
  Mission for each repository", "let other agents do this and report to me", "把这件事拆成几个
  Mission"). Not for an agent that Prowl started from New Mission, which has these rules already,
  not for a member of a Mission, and not for driving single panes (use prowl-cli).
metadata:
  prowl-summary: Teaches an agent that you started by hand to split a request into Prowl Missions, check their results, and report to you. Agents from New Mission do not need it.
---

# Prowl Coordinator

Run this first, and follow what it prints:

```bash
prowl mission card --coordinator
```

The card is the only source of the rules. Prowl keeps it current, so run the command for each new
request and do not work from memory. "The request" in the card is what the person asks you for.

- `MISSIONS_DISABLED`: Missions are off in this app. Tell the person, and do not go around it.
- `MISSION_PARENT_NOT_DURABLE` at `prowl mission start`: Prowl does not know your session, so it
  could not bring you back after a restart. Tell the person to start you from an Agent Profile in
  Prowl.
