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
| The parent accepts the result (part 2) | `running` or `interrupted` → `completed` |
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

# Part 2: ad hoc teams

The commands and their output are in the [contract](../013-prowl-cli/contracts/mission.md). This part records
the decisions.

## A brief is a task

A brief is an ordinary task with two more fields: the ID of its Mission and `isBrief`. The tasks that the lead gives
have the Mission too, and their `serves` is the open brief. So return, accept, the return limit, the notices and
the restart rules of tasks apply with no second copy.

Three rules are different for a brief:

- Only `mission report --kind result` submits it. `task done`, `task fail`, the old
  `agents dispatch-complete` and `task move` refuse it. B2 and B1b can then check the open work in one place.
- One brief is open at a time. The next one needs a decision on the last one.
- The acceptance of a brief completes the Mission in the same transaction, also when the Mission is interrupted. A
  new task after that starts the Mission again.

**The person is a giver.** The giver of a task was always a pane. It can now be `person`, because no pane is
the identity of the person. The person can decide on each brief, also on one that an agent gave, but not on a task
that a lead gave.

**The empty brief.** The person can start a team with no brief and type into the pane of the lead. The first
`assign` or `report` of the lead then opens a brief with a fixed text. Two commands can share it. If all commands
that use it fail, the brief goes away again, and a completed Mission stays completed. So the result has the same submissions and decisions as each other result, and a wait of the lead holds no
task.

A repeated `report` after the acceptance returns the first receipt. Without this rule, a retry with a lost answer
would open a new brief.

## A launch

`MissionLauncher` is the only code that opens the pane of a member:

1. Prepare the Profile launch. This step can suspend.
2. Make the task. The open brief can change during step 1, so this is after it.
   A brief that ended meanwhile refuses the start.
3. Open the pane, bind the task, then bind the place of the member.

A repeated `mission start` with the same ID is refused until the first one has its answer. A failure in any step
removes the pane, the task and the place. A failed start of a Mission keeps a new worktree,
because a setup script can have left work in it. The message names its path.

## The protocol card

The card has the rules and the commands of one seat, and the text of `--protocol`. Prowl freezes that text
at the start, so a member that starts later gets the same one.

| Runtime | Where the card is |
| --- | --- |
| Claude Code | `--append-system-prompt-file`, so it stays after a compaction of the context |
| Claude Code with an own `--append-system-prompt…` in the Profile | The first text. The option of the person wins |
| Others | The first text, before the line of the first task |

Each line that Prowl types to a member ends with `Your rules: prowl mission card`. A lead without a brief gets
its card and no task. In Claude Code it then starts with no turn at all.

## A member is gone

When a pane closes or an agent ends, each agent that gave this member a task without a result gets one inbox item
`member_gone`. It lists the tasks with the commands to move or cancel them. The item is in the transaction
that ends the launch, so a second signal of the same end makes no second item. The person has no inbox:
`mission status` and `mission log` show it. B2 decides on Needs You.

`agents resume` refuses a member of a Mission that is not closed, also in the app. B1c adds that resume.

## Who calls

`MissionCommandGuard.caller` ([031](031-mission-boundaries.md)) decides who runs a command, for `mission`, for `task`
and for the boundaries. So a shell that stays after its member ended is never the person, and neither is a shell that an
agent made. `start` and `assign` need the person or the current pane of an agent. `report` and `card` need the pane of a
live member.

## Hooks for the next slices

| Hook | Use |
| --- | --- |
| `CoordinationStore.willAssign`, `checkResult`, `checkAccept` | The rules of a team before a new task, a result and an acceptance (B2). A throw refuses the command before a write |
| The environment of `firstText` in `ProwlApp` | The token of the member (B1b) |

## Checks

- `MissionTeamTests` runs all commands with a real store and a launcher without panes. It covers each failure of a
  launch, the refusals and the notices.
- The scenarios `adhoc-mission` and `manual-start` run in the Swift harness, which restarts after each step, and in
  the real app with stub agents.
