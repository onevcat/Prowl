# 103.029 — B1a: Mission core and ad hoc teams

B1a has two pull requests:

| | Part 1: the core | Part 2: ad hoc teams |
| --- | --- | --- |
| Data | Database version 9, the state machine, the places of live members | A Mission field and a brief mark on tasks |
| Commands | `mission status`, `mission log` | `mission start`, `mission assign`, `mission report --kind result` |
| Rules | The switch, the three limits, one open Mission for each worktree, interrupted after a restart, a member is gone | The protocol card, the notice that a member is gone, the refusals of the command table |
| Accepted when | The tests of the machine and the store pass. A private copy of the app shows the switch off and on, and a stored Mission after a quit | The scenarios `adhoc-mission` and `manual-start` pass in the harness and with stub agents, and one live run passes |

No command of part 1 starts a Mission. A lead without a card cannot submit a result, so a start command
would be half of a command. The tests of part 1 use a temporary store and a small launcher.

# Part 1: the core

## The switch

`PROWL_MISSIONS=1` in the environment turns Missions on, in a Debug build only. With the switch off each
`prowl mission` command fails with `MISSIONS_DISABLED`, and the message names the variable. `prowl --help`
does not list the command. B13a makes a setting of the switch for Release builds and adds the commands to
the user manual.

The switch does not change the store. The migration and the restart rules always run.

## Tables

- `missions`: one row for each Mission and for each coordinator. The parent is the ID of the parent Mission and
  the ID of the parent agent. Thus the tree is in the store and needs no live pane.
- `mission_members`: a member has one name and one agent ID for its life. The agent ID stays when the member
  gets a new session, so its tasks, its inbox and its questions stay too.
- `mission_panes`: one row for each launch of this app process, and the only count of live members. A row is
  `starting`, `live` or `ended`. The rows go away at the next launch of the app.

A coordinator is a row of `missions` with one member. It has no worktree, lead or result, so the queries for
Missions do not return it. It exists only while a Mission needs it: a failed first start removes it. Prowl
makes it only for an agent with a live record and a native session.

## A start is one step

`registerMission` has no suspension between the check and the write:

1. A known Mission ID returns the first result, with no lead to launch. If the request is different, it fails.
2. Read the folder. A missing folder is refused.
3. Refuse a worktree that an open Mission uses.
4. Ask `worktreeRefusal`. B13a puts "an archive or a delete runs" there.
5. Check the depth and the live members, then write the Mission, its lead and the place of the lead.

The launcher then opens the pane. `bind` completes the start, and the Mission runs. `release` undoes the
registration completely. If the app quits between the two, the next launch also removes the Mission: no caller
got an answer, and there is no lead to resume.

A later member uses `reserve`, `bind` and `release` in the same way. `reserve` takes all its places or none.

## Which worktree it is

A Mission saves the ID, path, repository, branch and creation date of its worktree. `isSame(as:)` has three
answers: yes, no, and not known. Not known has the effect of no: Prowl does not resume or act by itself.

- **The date is read from the folder.** `Worktree.createdAt` can be the change date when there is no creation
  date, so it is not used.
- **A different branch is not a different worktree.** Members create and change branches in their
  worktree, and the Mission must still resume there. The branch is saved to show it.

## A pane keeps its identity

When the agent of a member ends, its pane can stay open with a shell. When a pane closes, Undo Close can bring it back. In
both cases the pane must not become "a pane with no agent", because such a pane acts for the person (B1b). So the
row of the launch gets the state `ended` and stays until the next launch of the app. It does not count as live.

A new launch of a member gets a new launch ID. The old ID cannot bind again.

## States

| Event | Effect |
| --- | --- |
| The lead has its pane | `starting` → `running` |
| Prowl starts | `running` → `interrupted`; `starting` → removed |
| The parent accepts the result (part 2) | `running` → `completed` |
| A new task (part 2) | `completed` → `running` |
| Close | Each state → `closed`. Refused while a child Mission is open |

A close frees the worktree and all places. It does not close panes; the minimal forced close of B13a does that. A
launch that is under way when its Mission closes cannot bind.

A coordinator does not become interrupted. Its state is the state of its agent record, and `agents resume`
brings it back.

## Limits

Three levels of Missions, six members in one Mission, 20 live members in all Missions. A coordinator uses one level and
is not a live member. A pane of a workflow that belongs to a Mission is not a member, but it counts as live. A member that
is gone does not count as live, but it keeps its place among the six, because it can come back.

## For the next slices

| Slice | Uses |
| --- | --- |
| B13a | `missions(using:)`, `worktreeRefusal`, `childMissions(of:)`, `missionPanes(of:)`, `closeMission` |
| B1b | `missionPane(at:)`, `missionParent(of:)`, `reserve` with `MissionPlace.pane` for the panes of a workflow |
| B2 | `missionMember(agentID:)`, `missionMembers(of:)` |
